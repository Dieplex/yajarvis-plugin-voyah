-- Voyah (TweaksRemote) — плагин голосового управления автомобилями Voyah для YaJarvis.
-- Работает с API https://app.voyahtweaks.ru/api/v2 через jarvis.fetch и jarvis.store.

local API_BASE = "https://app.voyahtweaks.ru/api/v2"
local YMAPS_HOME = "https://yandex.ru/maps/"
local YMAPS_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Safari/537.36"
local YMAPS_SESSION_TTL_MS = 1800000
local TANK_LITERS = 56
local VEHICLES_CACHE_TTL_MS = 300000

local STORE_ACCESS = "access_token"
local STORE_REFRESH = "refresh_token"
local STORE_DEVICE = "device_token"
local STORE_VIN = "selected_vin"
local STORE_VEHICLES = "vehicles_cache"
local STORE_CHALLENGE = "pending_challenge_id"
local STORE_CHALLENGE_EMAIL = "pending_challenge_email"
local STORE_ARRIVAL_REMINDERS = "arrival_reminders"

local DEFAULT_ARRIVAL_MINUTES = 5
local ARRIVAL_REMINDER_TTL_MS = 4 * 3600 * 1000
local ARRIVAL_MAX_REMINDERS = 5
local ARRIVAL_ROUTE_REFRESH_MS = 180000

local VALID_RUNTIMES = { 10, 15, 20, 30, 45, 60 }

local SENSITIVE_ACTIONS = {
  door_unlock = true,
  tailgate_open = true,
  windows_open = true,
  windows_vent = true,
  sunroof_open = true,
  sunroof_vent = true,
  sentry_off = true,
  keyless_start = true,
}

local ACTION_LABELS = {
  door_lock = { sent = "запереть двери", done = "Двери автомобиля заперты." },
  door_unlock = { sent = "отпереть двери", done = "Двери автомобиля открыты." },
  tailgate_open = { sent = "открыть багажник", done = "Багажник открыт." },
  tailgate_close = { sent = "закрыть багажник", done = "Багажник закрыт." },
  windows_open = { sent = "открыть окна", done = "Окна автомобиля открыты." },
  windows_close = { sent = "закрыть окна", done = "Окна автомобиля закрыты." },
  windows_vent = { sent = "приоткрыть окна для проветривания", done = "Окна переведены в режим проветривания." },
  sunroof_open = { sent = "открыть люк", done = "Люк автомобиля открыт." },
  sunroof_close = { sent = "закрыть люк", done = "Люк автомобиля закрыт." },
  sunroof_vent = { sent = "приоткрыть люк для проветривания", done = "Люк переведён в режим проветривания." },
  sentry_on = { sent = "включить режим охраны", done = "Режим охраны автомобиля включён." },
  sentry_off = { sent = "выключить режим охраны", done = "Режим охраны автомобиля выключен." },
  hazard_on = { sent = "включить аварийку", done = "Аварийная сигнализация включена." },
  search_start = { sent = "найти автомобиль сигналом и фарами", done = "Сигнал поиска автомобиля активирован." },
  search_stop = { sent = "обновить данные автомобиля", done = "Данные автомобиля обновлены." },
  keyless_start = { sent = "бесключевой запуск", done = "Бесключевой запуск активирован." },
}

local SENTRY_LABELS = {
  [1] = "выключена",
  [2] = "только датчик удара",
  [3] = "включена",
  [4] = "выключена из-за низкого заряда",
  [5] = "включается",
  [6] = "недоступна",
  [7] = "ошибка",
}

local state = {
  vehicles = nil,
  vehicles_at = 0,
  arrival_poll_gen = 0,
  arrival_backoff_ms = 0,
  ymaps = {
    csrf = nil,
    session_id = nil,
    cookies = {},
    at = 0,
  },
}

-- ============================================================================
-- Утилиты
-- ============================================================================

local function trim(s)
  return tostring(s or ""):match("^%s*(.-)%s*$")
end

local function norm(s)
  return jarvis.norm(tostring(s or ""))
end

local function to_num(v)
  if v == nil then return nil end
  local n = tonumber(v)
  if n == nil or n ~= n then return nil end
  return n
end

local function round(n, decimals)
  local mult = 10 ^ (decimals or 0)
  if n >= 0 then
    return math.floor(n * mult + 0.5) / mult
  end
  return math.ceil(n * mult - 0.5) / mult
end

local function clamp(n, lo, hi)
  if n < lo then return lo end
  if n > hi then return hi end
  return n
end

local function fmt_num(n, decimals)
  local r = round(n, decimals or 0)
  if decimals and decimals > 0 then
    local s = string.format("%." .. tostring(decimals) .. "f", r)
    s = s:gsub("0+$", ""):gsub("%.$", "")
    return s
  end
  return tostring(math.floor(r + (r >= 0 and 0.5 or -0.5)))
end

local function snap_runtime(val)
  local n = to_num(val)
  if not n then
    n = to_num(jarvis.settings and jarvis.settings.default_climate_runtime) or 15
  end
  local best = VALID_RUNTIMES[1]
  local best_diff = math.abs(n - best)
  for i = 2, #VALID_RUNTIMES do
    local d = math.abs(n - VALID_RUNTIMES[i])
    if d < best_diff then
      best = VALID_RUNTIMES[i]
      best_diff = d
    end
  end
  return best
end

local function snap_temp(val)
  local n = to_num(val)
  if not n then
    n = to_num(jarvis.settings and jarvis.settings.default_climate_temp) or 22
  end
  n = clamp(n, 15.5, 31.0)
  return math.floor(n * 2 + 0.5) / 2
end

local function valid_hhmm(s)
  local t = trim(s)
  local h, m = t:match("^(%d%d):(%d%d)$")
  if not h then return nil end
  local hn, mn = tonumber(h), tonumber(m)
  if not hn or not mn or hn > 23 or mn > 59 then return nil end
  return string.format("%02d:%02d", hn, mn)
end

local function uuid_v4()
  local b = {}
  for i = 1, 16 do
    b[i] = jarvis.random(0, 255)
  end
  b[7] = (b[7] & 0x0f) | 0x40
  b[9] = (b[9] & 0x3f) | 0x80
  return string.format(
    "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
    b[1], b[2], b[3], b[4],
    b[5], b[6],
    b[7], b[8],
    b[9], b[10],
    b[11], b[12], b[13], b[14], b[15], b[16]
  )
end

local function store_get_str(key)
  local v = jarvis.store.get(key)
  if type(v) == "string" and v ~= "" then return v end
  return nil
end

local function decode_json_safe(body)
  if type(body) ~= "string" or body == "" then return nil end
  local ok, data = pcall(jarvis.json.decode, body)
  if ok and type(data) == "table" then return data end
  return nil
end

local function format_age(age_sec)
  local sec = to_num(age_sec)
  if not sec or sec < 0 then return nil end
  if sec < 60 then return "меньше минуты назад" end
  local mins = math.floor(sec / 60)
  if mins < 60 then
    return tostring(mins) .. " мин назад"
  end
  local hours = math.floor(mins / 60)
  local rem_m = mins % 60
  if hours < 24 then
    if rem_m > 0 then
      return tostring(hours) .. " ч " .. tostring(rem_m) .. " мин назад"
    end
    return tostring(hours) .. " ч назад"
  end
  local days = math.floor(hours / 24)
  return tostring(days) .. " дн назад"
end

local function format_duration_hours(hours_val)
  local h = to_num(hours_val)
  if not h or h < 0 or h > 100 then return nil end
  local total_mins = math.floor(h * 60 + 0.5)
  if total_mins < 1 then return "менее минуты" end
  local hh = math.floor(total_mins / 60)
  local mm = total_mins % 60
  if hh > 0 and mm > 0 then
    return tostring(hh) .. " ч " .. tostring(mm) .. " мин"
  elseif hh > 0 then
    return tostring(hh) .. " ч"
  end
  return tostring(mm) .. " мин"
end

-- ============================================================================
-- HTTP и ошибки TweaksRemote API v2
-- ============================================================================

local function parse_api_error(status, body, fallback)
  local data = decode_json_safe(body)
  local detail = nil
  if data and data.detail ~= nil then
    if type(data.detail) == "string" and data.detail ~= "" then
      detail = data.detail
    elseif type(data.detail) == "table" and type(data.detail[1]) == "table" and type(data.detail[1].msg) == "string" then
      detail = data.detail[1].msg
    end
  end
  if status == 401 then
    return detail or "Требуется вход в аккаунт TweaksRemote."
  elseif status == 402 then
    return "Для управления автомобилем нужна активная подписка TweaksRemote."
  elseif status == 409 then
    return "Автомобиль сейчас не в сети."
  elseif status == 423 then
    return "Управление этим автомобилем отключено в аккаунте."
  elseif status == 429 then
    return "Слишком много запросов к серверу, попробуйте через минуту."
  elseif status == 503 then
    return "Шина автомобиля временно недоступна."
  end
  if detail then return detail end
  if fallback then return fallback end
  return "Сервер TweaksRemote вернул ошибку HTTP " .. tostring(status) .. "."
end

local function raw_fetch(method, path, opts)
  opts = opts or {}
  local url = API_BASE .. path
  local headers = opts.headers or {}
  local req_opts = {
    method = method,
    headers = headers,
    timeout_ms = opts.timeout_ms or 12000,
  }
  if opts.body ~= nil then
    req_opts.body = opts.body
  end
  local ok_req, res = pcall(jarvis.fetch, url, req_opts)
  if not ok_req then
    return nil, 0, "Ошибка сети при обращении к TweaksRemote: " .. tostring(res)
  end
  local parsed = decode_json_safe(res.body)
  if not res.ok then
    return parsed, res.status, parse_api_error(res.status, res.body)
  end
  return parsed or {}, res.status, nil
end

-- ============================================================================
-- Авторизация (токен, refresh, 2FA по email)
-- ============================================================================

local function save_tokens(access_token, refresh_token, device_token)
  if type(access_token) == "string" and access_token ~= "" then
    jarvis.store.set(STORE_ACCESS, access_token)
  end
  if type(refresh_token) == "string" and refresh_token ~= "" then
    jarvis.store.set(STORE_REFRESH, refresh_token)
  end
  if type(device_token) == "string" and device_token ~= "" then
    jarvis.store.set(STORE_DEVICE, device_token)
  end
end

local function clear_session()
  jarvis.store.set(STORE_ACCESS, nil)
  jarvis.store.set(STORE_REFRESH, nil)
  jarvis.store.set(STORE_CHALLENGE, nil)
  jarvis.store.set(STORE_CHALLENGE_EMAIL, nil)
  state.vehicles = nil
  state.vehicles_at = 0
end

local function login_with_credentials(username, password)
  username = trim(username)
  password = tostring(password or "")
  if username == "" or password == "" then
    return nil, "Укажите логин и пароль TweaksRemote в настройках плагина."
  end
  local headers = {
    ["Content-Type"] = "application/x-www-form-urlencoded",
  }
  local dev = store_get_str(STORE_DEVICE)
  if dev then
    headers["x-device-token"] = dev
  end
  local form = "grant_type=password&username=" .. jarvis.urlencode(username)
    .. "&password=" .. jarvis.urlencode(password)
  local data, status, err = raw_fetch("POST", "/auth/token", {
    headers = headers,
    body = form,
    timeout_ms = 15000,
  })
  if err then
    if status == 401 then
      return nil, "Неверный логин или пароль TweaksRemote."
    end
    return nil, err
  end
  if type(data) ~= "table" then
    return nil, "Неожиданный ответ сервера при входе."
  end
  if type(data.challenge_id) == "string" and data.challenge_id ~= "" then
    jarvis.store.set(STORE_CHALLENGE, data.challenge_id)
    jarvis.store.set(STORE_CHALLENGE_EMAIL, tostring(data.email or ""))
    return {
      challenge = true,
      challenge_id = data.challenge_id,
      email = tostring(data.email or ""),
      resend_after = to_num(data.resend_after) or 60,
    }, nil
  end
  if type(data.access_token) == "string" and data.access_token ~= "" then
    save_tokens(data.access_token, data.refresh_token, data.device_token)
    jarvis.store.set(STORE_CHALLENGE, nil)
    jarvis.store.set(STORE_CHALLENGE_EMAIL, nil)
    return { ok = true }, nil
  end
  return nil, "Сервер не вернул токен доступа."
end

local function verify_otp(code)
  local cid = store_get_str(STORE_CHALLENGE)
  if not cid then
    return nil, "Нет активного запроса подтверждения. Нажмите «Войти / Проверить подключение» заново."
  end
  local clean_code = trim(code):gsub("%s+", "")
  if clean_code == "" then
    return nil, "Введите код подтверждения из письма."
  end
  local ok_enc, body = pcall(jarvis.json.encode, {
    challenge_id = cid,
    code = clean_code,
  })
  if not ok_enc then
    return nil, "Не удалось сформировать запрос подтверждения."
  end
  local data, _, err = raw_fetch("POST", "/auth/token/verify", {
    headers = { ["Content-Type"] = "application/json" },
    body = body,
    timeout_ms = 15000,
  })
  if err then
    return nil, err
  end
  if type(data) == "table" and type(data.access_token) == "string" and data.access_token ~= "" then
    save_tokens(data.access_token, data.refresh_token, data.device_token)
    jarvis.store.set(STORE_CHALLENGE, nil)
    jarvis.store.set(STORE_CHALLENGE_EMAIL, nil)
    return true, nil
  end
  return nil, "Не удалось подтвердить код. Попробуйте снова."
end

local function refresh_session()
  local rt = store_get_str(STORE_REFRESH)
  if rt then
    local ok_enc, body = pcall(jarvis.json.encode, { refresh_token = rt })
    if ok_enc then
      local data, status, err = raw_fetch("POST", "/auth/refresh", {
        headers = { ["Content-Type"] = "application/json" },
        body = body,
        timeout_ms = 12000,
      })
      if not err and type(data) == "table" and type(data.access_token) == "string" and data.access_token ~= "" then
        save_tokens(data.access_token, data.refresh_token, nil)
        return true, nil
      end
      if status == 401 or status == 403 then
        clear_session()
      elseif err then
        return false, err
      end
    end
  end

  local u = trim(jarvis.settings and jarvis.settings.username)
  local p = tostring((jarvis.settings and jarvis.settings.password) or "")
  if u ~= "" and p ~= "" then
    local res, lerr = login_with_credentials(u, p)
    if lerr then return false, lerr end
    if res and res.ok then return true, nil end
    if res and res.challenge then
      return false, "Нужно подтвердить вход кодом из письма в панели настроек плагина."
    end
  end
  return false, "Не выполнен вход в TweaksRemote. Откройте настройки плагина и нажмите «Войти / Проверить подключение»."
end

local function api_request(method, path, payload, timeout_ms)
  local token = store_get_str(STORE_ACCESS)
  if not token then
    local ok_ref, rerr = refresh_session()
    if not ok_ref then
      return nil, 401, rerr
    end
    token = store_get_str(STORE_ACCESS)
  end

  local body = nil
  if payload ~= nil then
    local ok_enc, encoded = pcall(jarvis.json.encode, payload)
    if not ok_enc then
      return nil, 0, "Ошибка кодирования запроса."
    end
    body = encoded
  end

  local function do_call(tok)
    local headers = {
      ["Authorization"] = "Bearer " .. tok,
    }
    if body ~= nil then
      headers["Content-Type"] = "application/json"
    end
    return raw_fetch(method, path, {
      headers = headers,
      body = body,
      timeout_ms = timeout_ms or 12000,
    })
  end

  local data, status, err = do_call(token)
  if status == 401 then
    local ok_ref, rerr = refresh_session()
    if not ok_ref then
      return nil, 401, rerr
    end
    token = store_get_str(STORE_ACCESS)
    data, status, err = do_call(token)
  end
  return data, status, err
end

-- ============================================================================
-- Профиль и выбор автомобиля
-- ============================================================================

local function fetch_me(force)
  local now = jarvis.now()
  if not force and state.vehicles and (now - state.vehicles_at) < VEHICLES_CACHE_TTL_MS then
    return { vehicles = state.vehicles }, nil
  end
  local data, _, err = api_request("GET", "/me", nil, 10000)
  if err then
    return nil, err
  end
  local list = {}
  if type(data.vehicles) == "table" then
    for _, v in ipairs(data.vehicles) do
      if type(v) == "table" and type(v.vin) == "string" and v.vin ~= "" then
        list[#list + 1] = {
          vin = v.vin,
          name = trim(v.name) ~= "" and trim(v.name) or v.vin,
          can_manage = v.can_manage ~= false,
          disabled = v.disabled == true,
        }
      end
    end
  end
  state.vehicles = list
  state.vehicles_at = now
  jarvis.store.set(STORE_VEHICLES, list)
  return data, nil
end

local function get_vehicles_list(force)
  local _, err = fetch_me(force)
  if err then
    local cached = jarvis.store.get(STORE_VEHICLES)
    if type(cached) == "table" and #cached > 0 then
      return cached, nil
    end
    return nil, err
  end
  return state.vehicles or {}, nil
end

local function resolve_vehicle(hint, require_manage)
  local vehicles, err = get_vehicles_list(false)
  if err then
    local fallback_vin = trim(jarvis.settings and jarvis.settings.vin)
    if fallback_vin == "" then fallback_vin = store_get_str(STORE_VIN) or "" end
    if fallback_vin ~= "" then
      return { vin = fallback_vin, name = "Voyah", can_manage = true, disabled = false }, nil
    end
    return nil, err
  end

  local picked = nil
  local h = norm(hint or "")
  if h ~= "" then
    for _, v in ipairs(vehicles) do
      local vn = norm(v.name)
      local vv = norm(v.vin)
      if vn == h or vv == h or vn:find(h, 1, true) or vv:sub(-#h) == h then
        picked = v
        break
      end
    end
  end

  if not picked then
    local cfg_vin = trim(jarvis.settings and jarvis.settings.vin)
    local sel_vin = cfg_vin ~= "" and cfg_vin or (store_get_str(STORE_VIN) or "")
    if sel_vin ~= "" then
      local sel_norm = norm(sel_vin)
      for _, v in ipairs(vehicles) do
        if norm(v.vin) == sel_norm then
          picked = v
          break
        end
      end
      if not picked and cfg_vin ~= "" then
        picked = { vin = cfg_vin, name = "Voyah", can_manage = true, disabled = false }
      end
    end
  end

  if not picked then
    for _, v in ipairs(vehicles) do
      if not v.disabled then
        picked = v
        break
      end
    end
  end
  if not picked and #vehicles > 0 then
    picked = vehicles[1]
  end

  if not picked then
    return nil, "В аккаунте TweaksRemote не найдено автомобилей."
  end

  if require_manage then
    if picked.disabled then
      return nil, "Управление автомобилем " .. picked.name .. " отключено."
    end
    if not picked.can_manage then
      return nil, "У вашей учётной записи нет прав на управление автомобилем " .. picked.name .. "."
    end
  end
  return picked, nil
end

-- ============================================================================
-- Яндекс Карты (геокодинг, маршруты с пробками, поиск рядом без API-ключа)
-- ============================================================================

local YMAPS_MODES = {
  driving = { yandex = "auto", label = "на машине" },
  walking = { yandex = "pedestrian", label = "пешком" },
  transit = { yandex = "masstransit", label = "на общественном транспорте" },
  bicycle = { yandex = "bicycle", label = "на велосипеде" },
  scooter = { yandex = "scooter", label = "на самокате" },
}

local function parse_travel_mode(raw)
  local m = norm(raw or "")
  if m == "walking" or m == "walk" or m == "foot" or m == "pedestrian" or m == "пешком" then
    return "walking"
  elseif m == "transit" or m == "masstransit" or m == "public" or m == "bus" or m == "транспорт" then
    return "transit"
  elseif m == "bicycle" or m == "bike" or m == "велосипед" then
    return "bicycle"
  elseif m == "scooter" or m == "самокат" then
    return "scooter"
  end
  return "driving"
end

local function ru_plural(count, one, few, many)
  local n = math.floor(math.abs(count))
  local last_two = n % 100
  local last = n % 10
  if last_two >= 11 and last_two <= 14 then
    return many
  elseif last == 1 then
    return one
  elseif last >= 2 and last <= 4 then
    return few
  end
  return many
end

local function format_minutes_ru(seconds)
  local total = math.floor(seconds / 60 + 0.5)
  if total < 1 then total = 1 end
  if total < 60 then
    local word = (total == 1) and "минуту" or ((total >= 2 and total <= 4) and "минуты" or ru_plural(total, "минуту", "минуты", "минут"))
    return tostring(total) .. " " .. word
  end
  local hours = math.floor(total / 60)
  local mins = total % 60
  local hword = ru_plural(hours, "час", "часа", "часов")
  if mins == 0 then
    return tostring(hours) .. " " .. hword
  end
  local mword = ru_plural(mins, "минуту", "минуты", "минут")
  return tostring(hours) .. " " .. hword .. " " .. tostring(mins) .. " " .. mword
end

local function format_distance_ru(meters)
  if meters < 1000 then
    local val = math.floor(meters / 10 + 0.5) * 10
    if val < 10 then val = 10 end
    return tostring(val) .. " " .. ru_plural(val, "метр", "метра", "метров")
  end
  local km = round(meters / 1000, 1)
  if math.abs(km - math.floor(km + 0.5)) < 0.05 then
    local v = math.floor(km + 0.5)
    return tostring(v) .. " " .. ru_plural(v, "километр", "километра", "километров")
  end
  return string.format("%.1f", km):gsub("%.", ",") .. " километра"
end

local function format_eta_hhmm(duration_s)
  if type(jarvis.date) ~= "function" then return nil end
  local target_ms = jarvis.now() + math.floor(duration_s * 1000)
  local ok, d = pcall(jarvis.date, target_ms)
  if ok and type(d) == "table" and d.hour ~= nil and d.min ~= nil then
    return string.format("%02d:%02d", d.hour, d.min)
  end
  return nil
end

local function haversine_m(lat1, lon1, lat2, lon2)
  local rad = math.pi / 180
  local dlat = (lat2 - lat1) * rad
  local dlon = (lon2 - lon1) * rad
  local a = math.sin(dlat / 2) ^ 2
    + math.cos(lat1 * rad) * math.cos(lat2 * rad) * math.sin(dlon / 2) ^ 2
  return 6371000 * 2 * math.atan(math.sqrt(a), math.sqrt(math.max(0, 1 - a)))
end

local function ymaps_clean_text(s)
  return tostring(s or ""):gsub("\194\160", " "):gsub("%s+", " "):match("^%s*(.-)%s*$")
end

local function ymaps_encode_component(s)
  local str = tostring(s or "")
  local out = {}
  for i = 1, #str do
    local b = str:byte(i)
    if (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122)
      or b == 45 or b == 95 or b == 46 or b == 126
      or b == 39 or b == 42 or b == 40 or b == 41
    then
      out[#out + 1] = string.char(b)
    else
      out[#out + 1] = string.format("%%%02X", b)
    end
  end
  return table.concat(out)
end

local function ymaps_djb2(s)
  local h = 5381
  for i = 1, #s do
    h = ((h * 33) & 0xffffffff) ~ s:byte(i)
  end
  return tostring(h)
end

local function ymaps_signed_query(params)
  local keys = {}
  for k in pairs(params) do
    keys[#keys + 1] = k
  end
  table.sort(keys)
  local parts = {}
  for _, k in ipairs(keys) do
    parts[#parts + 1] = ymaps_encode_component(k) .. "=" .. ymaps_encode_component(params[k])
  end
  local query = table.concat(parts, "&")
  return query .. "&s=" .. ymaps_djb2(query)
end

local function ymaps_update_cookies(headers)
  if type(headers) ~= "table" then return end
  local sc = headers["set-cookie"]
  if type(sc) ~= "string" or sc == "" then return end
  for line in (sc .. "\n"):gmatch("(.-)\n") do
    local pair = line:match("^%s*([^;]+)")
    if pair then
      local k, v = pair:match("^([^=]+)=(.*)$")
      if k and v then
        state.ymaps.cookies[trim(k)] = trim(v)
      end
    end
  end
end

local function ymaps_cookie_header()
  local parts = {}
  for k, v in pairs(state.ymaps.cookies) do
    parts[#parts + 1] = k .. "=" .. v
  end
  return table.concat(parts, "; ")
end

local function ymaps_bootstrap()
  state.ymaps.cookies = {}
  local ok_req, res = pcall(jarvis.fetch, YMAPS_HOME, {
    method = "GET",
    headers = {
      ["User-Agent"] = YMAPS_UA,
      ["Accept"] = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
      ["Accept-Language"] = "ru-RU,ru;q=0.9,en;q=0.8",
    },
    timeout_ms = 12000,
  })
  if not ok_req then
    return nil, "Нет связи с Яндекс Картами: " .. tostring(res)
  end
  if not res.ok then
    return nil, "Яндекс Карты ответили ошибкой HTTP " .. tostring(res.status) .. "."
  end
  if type(res.headers) ~= "table" then
    return nil, "Для интеграции с Яндекс Картами требуется YaJarvis 0.11.9 или новее."
  end
  ymaps_update_cookies(res.headers)
  local body = tostring(res.body or "")
  local csrf = body:match('"csrfToken"%s*:%s*"([^"]+)"')
  local sid = body:match('"sessionId"%s*:%s*"([^"]+)"')
  if not csrf or not sid then
    return nil, "Яндекс Карты не выдали параметры сессии."
  end
  state.ymaps.csrf = csrf
  state.ymaps.session_id = sid
  state.ymaps.at = jarvis.now()
  return true, nil
end

local function ymaps_ensure_session(force)
  if not force and state.ymaps.csrf and state.ymaps.session_id
    and (jarvis.now() - state.ymaps.at) < YMAPS_SESSION_TTL_MS
  then
    return true, nil
  end
  return ymaps_bootstrap()
end

local function ymaps_call_signed(path, params)
  for attempt = 1, 2 do
    local ok_s, serr = ymaps_ensure_session(attempt == 2)
    if not ok_s then return nil, serr end
    local req_params = {}
    for k, v in pairs(params) do
      req_params[k] = tostring(v)
    end
    req_params.csrfToken = state.ymaps.csrf
    req_params.sessionId = state.ymaps.session_id
    local url = "https://yandex.ru" .. path .. "?" .. ymaps_signed_query(req_params)
    local headers = {
      ["User-Agent"] = YMAPS_UA,
      ["Accept"] = "*/*",
      ["Accept-Language"] = "ru-RU,ru;q=0.9,en;q=0.8",
      ["Origin"] = "https://yandex.ru",
      ["Referer"] = YMAPS_HOME,
    }
    local ch = ymaps_cookie_header()
    if ch ~= "" then
      headers["Cookie"] = ch
    end
    local ok_req, res = pcall(jarvis.fetch, url, {
      method = "GET",
      headers = headers,
      timeout_ms = 12000,
    })
    if not ok_req then
      return nil, "Нет связи с Яндекс Картами: " .. tostring(res)
    end
    ymaps_update_cookies(res.headers)
    if not res.ok then
      return nil, "Яндекс Карты ответили ошибкой HTTP " .. tostring(res.status) .. "."
    end
    local data = decode_json_safe(res.body)
    if not data then
      return nil, "Яндекс Карты вернули некорректный ответ."
    end
    if type(data.data) == "table" then
      return data, nil
    end
    if data.csrfToken ~= nil and attempt == 1 then
      -- Сессия устарела — переинициализируем и повторим
    else
      local msg = (type(data.error) == "table" and data.error.message) or data.message
      if type(msg) == "string" and msg ~= "" then
        return nil, "Яндекс Карты: " .. msg
      end
      return nil, "Яндекс Карты не приняли запрос."
    end
  end
  return nil, "Не удалось обновить сессию Яндекс Карт."
end

local function ymaps_search_items(query, lon, lat, spn, results)
  local ll = string.format("%.6f,%.6f", lon, lat)
  local params = {
    add_type = "direct",
    ajax = "1",
    direct_page_id = "670942",
    lang = "ru_RU",
    ll = ll,
    mode = "uri",
    origin = "maps-form",
    results = tostring(results or 10),
    snippets = "masstransit/2.x,panoramas/1.x,businessrating/1.x,photos/2.x",
    text = trim(query),
    z = spn and "13" or "11",
  }
  if spn then
    params.spn = spn
  end
  local resp, err = ymaps_call_signed("/maps/api/search", params)
  if err then return nil, err end
  local raw_items = (type(resp.data) == "table" and type(resp.data.items) == "table") and resp.data.items or {}
  local out = {}
  for _, item in ipairs(raw_items) do
    if type(item) == "table" and type(item.coordinates) == "table" and #item.coordinates >= 2 then
      local ilon = to_num(item.coordinates[1])
      local ilat = to_num(item.coordinates[2])
      if ilon and ilat then
        local title = ymaps_clean_text(item.title)
        local desc = ymaps_clean_text(item.description)
        local addr = ymaps_clean_text(item.address)
        local label = addr ~= "" and addr or (desc ~= "" and (title .. ", " .. desc) or title)
        if label ~= "" then
          out[#out + 1] = {
            title = title ~= "" and title or label,
            address = label,
            lon = ilon,
            lat = ilat,
          }
        end
      end
    end
  end
  return out, nil
end

local function ymaps_reverse_geocode(lat, lon)
  local q = string.format("%.6f, %.6f", lat, lon)
  local items, err = ymaps_search_items(q, lon, lat, nil, 5)
  if err or not items or #items == 0 then
    return nil, err
  end
  return items[1].address, nil
end

local function ymaps_build_route(from_lon, from_lat, to_lon, to_lat, mode_key)
  local m = YMAPS_MODES[mode_key] or YMAPS_MODES.driving
  local rll = string.format("%.6f,%.6f~%.6f,%.6f", from_lon, from_lat, to_lon, to_lat)
  local resp, err = ymaps_call_signed("/maps/api/router/buildRoute", {
    ajax = "1",
    isHDRoutesExperiment = "true",
    isIntercityRoute = "true",
    lang = "ru",
    locale = "ru_RU",
    mode = "best",
    rll = rll,
    type = m.yandex,
  })
  if err then return nil, err end
  local routes = (type(resp.data) == "table" and type(resp.data.routes) == "table") and resp.data.routes or {}
  local route = routes[1]
  if type(route) ~= "table" then
    return nil, "Яндекс Карты не смогли построить маршрут."
  end
  local duration_s = to_num(route.duration) or 0
  if duration_s <= 0 then
    return nil, "Яндекс Карты не смогли рассчитать время маршрута."
  end
  local dist_m = (type(route.distance) == "table" and to_num(route.distance.value)) or to_num(route.distance) or 0
  local in_traffic_s = to_num(route.durationInTraffic)
  local transfers = to_num(route.transfersCount)
  return {
    duration_s = duration_s,
    in_traffic_s = in_traffic_s,
    distance_m = dist_m,
    transfers = transfers,
    mode = mode_key,
  }, nil
end

local function resolve_favorite_address(raw_place)
  local p = trim(raw_place)
  local pn = norm(p)
  if pn == "дом" or pn == "домой" or pn == "дома" or pn == "до дома" or pn == "от дома" then
    local home = trim(jarvis.settings and jarvis.settings.home_address)
    if home == "" then
      return nil, "Домашний адрес не задан. Укажите его в настройках плагина Voyah."
    end
    return home, nil
  end
  if pn == "работа" or pn == "работу" or pn == "на работу" or pn == "до работы" or pn == "с работы" or pn == "от работы" then
    local work = trim(jarvis.settings and jarvis.settings.work_address)
    if work == "" then
      return nil, "Рабочий адрес не задан. Укажите его в настройках плагина Voyah."
    end
    return work, nil
  end
  if p == "" then
    return nil, "Укажите адрес или место назначения."
  end
  return p, nil
end

-- ============================================================================
-- Телеметрия и форматирование для озвучки
-- ============================================================================

local function is_climate_active(s)
  if type(s) ~= "table" then return nil end
  local r1 = to_num(s.AC_RemResp_Sts)
  local r2 = to_num(s.AC_RemCool_Sts)
  local r3 = to_num(s.AC_RemHeat_Sts)
  local sys = to_num(s.ac_systemOnOffSts)
  local rem = to_num(s.bcm_remoteMode)
  if r1 == nil and r2 == nil and r3 == nil and (sys == nil or rem == nil) then
    return nil
  end
  if r1 == 2 or r2 == 2 or r3 == 2 or (sys == 1 and rem == 2) then
    return true
  end
  return false
end

local function is_charging_active(tlm)
  local cs = tostring(tlm.chg_state or "")
  return cs == "park_charge" or cs == "charging"
end

local function format_battery_part(tlm, detailed)
  local s = type(tlm.sensors) == "table" and tlm.sensors or {}
  local parts = {}
  local soc = to_num(tlm.soc_pct) or to_num(s.bms_SOC)
  if soc then
    parts[#parts + 1] = "заряд батареи " .. fmt_num(soc, 0) .. " процентов"
  end
  local ev_range = to_num(s.vcu_remainingMileageReal) or to_num(s.vcu_remainingMileage)
  if ev_range then
    parts[#parts + 1] = "запас хода на электричестве " .. fmt_num(ev_range, 0) .. " километров"
  end
  if is_charging_active(tlm) then
    local chg_type = ""
    if to_num(s.bms_dcChargeConnection) == 1 then
      chg_type = "быстрая "
    elseif to_num(s.bms_acChargeConnection) == 1 then
      chg_type = "медленная "
    end
    local line = "идёт " .. chg_type .. "зарядка"
    local kw = to_num(s.IC_ChargingPower)
    if kw and kw > 0 then
      line = line .. ", мощность " .. fmt_num(kw, 1) .. " киловатта"
    end
    local rem = format_duration_hours(s.bms_remainChargeTime)
    if rem then
      line = line .. ", осталось примерно " .. rem
    end
    parts[#parts + 1] = line
  elseif detailed then
    parts[#parts + 1] = "машина не заряжается"
  end

  if detailed then
    local limit = to_num(s.bms_maxChargeSOC)
    if limit then
      parts[#parts + 1] = "лимит зарядки " .. fmt_num(limit, 0) .. " процентов"
    end
    local soh = to_num(s.bms_SOH)
    if soh then
      parts[#parts + 1] = "здоровье тяговой батареи " .. fmt_num(soh, 0) .. " процентов"
    end
    local v12 = to_num(s.v12_volt)
    if not v12 or v12 == 0 then v12 = to_num(s.dcdc_volt) end
    if v12 then
      local v12_str = "аккумулятор 12 вольт: " .. fmt_num(v12, 1) .. " вольта"
      local v12_soh = to_num(s.batt12v_soh)
      if v12_soh then
        v12_str = v12_str .. ", состояние " .. fmt_num(v12_soh, 0) .. " процентов"
      end
      parts[#parts + 1] = v12_str
    end
  end
  return parts
end

local function format_fuel_part(tlm, detailed)
  local s = type(tlm.sensors) == "table" and tlm.sensors or {}
  local parts = {}
  local fuel_pct = to_num(s.fuel_pct)
  if fuel_pct then
    local liters = round(fuel_pct / 100 * TANK_LITERS, 1)
    parts[#parts + 1] = "топливо " .. fmt_num(fuel_pct, 0) .. " процентов, примерно " .. fmt_num(liters, 1) .. " литра"
  end
  local fuel_range = to_num(s.fuel_range_km)
  if fuel_range then
    parts[#parts + 1] = "запас хода на топливе " .. fmt_num(fuel_range, 0) .. " километров"
  end
  if detailed then
    local fuel_cap = to_num(s.bcm_fuelCapSts)
    if fuel_cap and fuel_cap ~= 0 then
      parts[#parts + 1] = "лючок бензобака открыт"
    end
    local chg_cap = to_num(s.bcm_chrgCapSts)
    if chg_cap and chg_cap ~= 0 then
      parts[#parts + 1] = "лючок зарядки открыт"
    end
  end
  return parts
end

local function format_climate_part(tlm)
  local s = type(tlm.sensors) == "table" and tlm.sensors or {}
  local parts = {}
  local cabin = to_num(s.ac_cabinTemp)
  if cabin then
    parts[#parts + 1] = "в салоне " .. fmt_num(cabin, 1) .. " градуса"
  end
  local ambient = to_num(s.ac_ambientTemp)
  if ambient then
    parts[#parts + 1] = "на улице " .. fmt_num(ambient, 1) .. " градуса"
  end
  local active = is_climate_active(s)
  if active == true then
    parts[#parts + 1] = "удалённый климат включён"
  elseif active == false then
    parts[#parts + 1] = "удалённый климат выключен"
  end
  return parts
end

local function format_security_part(tlm, detailed)
  local s = type(tlm.sensors) == "table" and tlm.sensors or {}
  local parts = {}

  local lock = to_num(s.lock_fl)
  if lock == 0 then
    parts[#parts + 1] = "замки закрыты"
  elseif lock ~= nil then
    parts[#parts + 1] = "замки открыты"
  end

  local open_doors = {}
  if to_num(s.door_fl) and to_num(s.door_fl) ~= 0 then open_doors[#open_doors + 1] = "водительская дверь" end
  if to_num(s.door_fr) and to_num(s.door_fr) ~= 0 then open_doors[#open_doors + 1] = "передняя правая дверь" end
  if to_num(s.door_rl) and to_num(s.door_rl) ~= 0 then open_doors[#open_doors + 1] = "задняя левая дверь" end
  if to_num(s.door_rr) and to_num(s.door_rr) ~= 0 then open_doors[#open_doors + 1] = "задняя правая дверь" end
  if to_num(s.hood) and to_num(s.hood) ~= 0 then open_doors[#open_doors + 1] = "капот" end
  local tg = to_num(s.tailgate)
  if tg ~= nil and tg ~= 1 then open_doors[#open_doors + 1] = "багажник" end

  if #open_doors > 0 then
    parts[#parts + 1] = "открыто: " .. table.concat(open_doors, ", ")
  elseif detailed then
    parts[#parts + 1] = "все двери, капот и багажник закрыты"
  end

  local open_wins = {}
  local ajar_wins = {}
  local win_map = {
    { "win_lf", "переднее левое" },
    { "win_rf", "переднее правое" },
    { "win_lr", "заднее левое" },
    { "win_rr", "заднее правое" },
  }
  local any_win_sensor = false
  for _, w in ipairs(win_map) do
    local val = to_num(s[w[1]])
    if val ~= nil then
      any_win_sensor = true
      if val == 0 then
        ajar_wins[#ajar_wins + 1] = w[2]
      elseif val ~= 2 then
        open_wins[#open_wins + 1] = w[2]
      end
    end
  end
  if #open_wins > 0 then
    parts[#parts + 1] = "открыты окна: " .. table.concat(open_wins, ", ")
  end
  if #ajar_wins > 0 then
    parts[#parts + 1] = "приоткрыты окна: " .. table.concat(ajar_wins, ", ")
  end
  if detailed and any_win_sensor and #open_wins == 0 and #ajar_wins == 0 then
    parts[#parts + 1] = "все окна закрыты"
  end

  local sr = to_num(s.sunroof)
  if sr ~= nil then
    if sr == 3 then
      if detailed then parts[#parts + 1] = "люк закрыт" end
    elseif sr == 0 or sr == 5 then
      parts[#parts + 1] = "люк в режиме проветривания"
    else
      parts[#parts + 1] = "люк открыт"
    end
  end

  if detailed then
    local sentry = to_num(s.sentry_switch)
    if sentry and SENTRY_LABELS[sentry] then
      parts[#parts + 1] = "охрана " .. SENTRY_LABELS[sentry]
    end
  end

  local haz = to_num(s.hazard)
  if haz and haz ~= 0 then
    parts[#parts + 1] = "включена аварийка"
  end

  return parts
end

local function format_tires_part(tlm)
  local s = type(tlm.sensors) == "table" and tlm.sensors or {}
  local tires = {
    { "переднее левое", "bcm_tyreLFPressure", "bcm_tyreLFTemp" },
    { "переднее правое", "bcm_tyreRFPressure", "bcm_tyreRFTemp" },
    { "заднее левое", "bcm_tyreLRPressure", "bcm_tyreLRTemp" },
    { "заднее правое", "bcm_tyreRRPressure", "bcm_tyreRRTemp" },
  }
  local parts = {}
  for _, t in ipairs(tires) do
    local p = to_num(s[t[2]])
    local temp = to_num(s[t[3]])
    if p or temp then
      local line = t[1]
      if p then line = line .. " " .. fmt_num(p, 1) .. " бар" end
      if temp then line = line .. ", " .. fmt_num(temp, 0) .. " градусов" end
      parts[#parts + 1] = line
    end
  end
  if #parts == 0 then
    return { "данные по давлению в шинах сейчас недоступны" }
  end
  return parts
end

local function format_location_part(tlm, with_address)
  local parts = {}
  local km = to_num(tlm.mileage_km)
  if km then
    parts[#parts + 1] = "пробег " .. fmt_num(km, 0) .. " километров"
  end
  if type(tlm.gps) == "table" then
    local lat = to_num(tlm.gps.lat)
    local lon = to_num(tlm.gps.lon)
    if lat and lon then
      local addr = nil
      if with_address then
        addr = ymaps_reverse_geocode(lat, lon)
      end
      if addr and addr ~= "" then
        parts[#parts + 1] = "адрес " .. addr
      else
        parts[#parts + 1] = "координаты " .. fmt_num(lat, 5) .. ", " .. fmt_num(lon, 5)
      end
    end
  end
  if #parts == 0 then
    return { "данные о пробеге и местоположении недоступны" }
  end
  return parts
end

local function append_all(dst, src)
  for _, v in ipairs(src) do
    dst[#dst + 1] = v
  end
end

local function format_telemetry(tlm, section, veh_name)
  section = section or "summary"
  local parts = {}
  if tlm.online == false then
    local age = format_age(tlm.age_sec)
    if age then
      parts[#parts + 1] = "машина не в сети, последние данные " .. age
    else
      parts[#parts + 1] = "машина сейчас не в сети"
    end
  end

  if section == "battery" then
    append_all(parts, format_battery_part(tlm, true))
  elseif section == "fuel" then
    append_all(parts, format_fuel_part(tlm, true))
  elseif section == "climate" then
    append_all(parts, format_climate_part(tlm))
  elseif section == "security" then
    append_all(parts, format_security_part(tlm, true))
  elseif section == "tires" then
    append_all(parts, format_tires_part(tlm))
  elseif section == "location" then
    append_all(parts, format_location_part(tlm, true))
  elseif section == "all" then
    append_all(parts, format_battery_part(tlm, true))
    append_all(parts, format_fuel_part(tlm, true))
    append_all(parts, format_climate_part(tlm))
    append_all(parts, format_security_part(tlm, true))
    append_all(parts, format_tires_part(tlm))
    append_all(parts, format_location_part(tlm, true))
  else
    -- summary
    append_all(parts, format_battery_part(tlm, false))
    append_all(parts, format_fuel_part(tlm, false))
    append_all(parts, format_climate_part(tlm))
    append_all(parts, format_security_part(tlm, false))
  end

  if #parts == 0 then
    return "Нет доступных данных телеметрии по автомобилю " .. veh_name .. "."
  end
  local text = table.concat(parts, "; ")
  return veh_name .. ": " .. text .. "."
end

local function get_vehicle_status(section, vehicle_hint)
  local veh, err = resolve_vehicle(vehicle_hint, false)
  if err then return err end
  local tlm, _, terr = api_request("GET", "/vehicles/" .. jarvis.urlencode(veh.vin) .. "/telemetry", nil, 12000)
  if terr then return terr end
  return format_telemetry(tlm, section, veh.name)
end

local function get_vehicle_gps_and_telemetry(vehicle_hint)
  local veh, err = resolve_vehicle(vehicle_hint, false)
  if err then return nil, nil, nil, nil, err end
  local tlm, _, terr = api_request("GET", "/vehicles/" .. jarvis.urlencode(veh.vin) .. "/telemetry", nil, 12000)
  if terr then return nil, nil, nil, nil, terr end
  if type(tlm.gps) ~= "table" then
    return nil, nil, nil, nil, "Координаты автомобиля " .. veh.name .. " сейчас недоступны."
  end
  local lat = to_num(tlm.gps.lat)
  local lon = to_num(tlm.gps.lon)
  if not lat or not lon or (lat == 0 and lon == 0) then
    return nil, nil, nil, nil, "Координаты автомобиля " .. veh.name .. " сейчас недоступны."
  end
  return veh, tlm, lat, lon, nil
end

local function handle_route_action(args)
  args = type(args) == "table" and args or {}
  local place_query, perr = resolve_favorite_address(args.place or args.destination or args.to)
  if perr then return perr end

  local direction = trim(args.direction)
  if direction ~= "to_car" then direction = "from_car" end
  local mode = parse_travel_mode(args.mode)

  local veh, tlm, car_lat, car_lon, gerr = get_vehicle_gps_and_telemetry(args.vehicle)
  if gerr then return gerr end

  local found, serr = ymaps_search_items(place_query, car_lon, car_lat, nil, 10)
  if serr then return serr end
  if not found or #found == 0 then
    return "Яндекс Карты не нашли адрес «" .. place_query .. "»."
  end
  local target = found[1]

  local from_lon, from_lat, to_lon, to_lat
  if direction == "to_car" then
    from_lon, from_lat = target.lon, target.lat
    to_lon, to_lat = car_lon, car_lat
  else
    from_lon, from_lat = car_lon, car_lat
    to_lon, to_lat = target.lon, target.lat
  end

  local route, rerr = ymaps_build_route(from_lon, from_lat, to_lon, to_lat, mode)
  if rerr then return rerr end

  local effective_s = (mode == "driving" and route.in_traffic_s) or route.duration_s
  local mode_label = (YMAPS_MODES[mode] or YMAPS_MODES.driving).label
  local eta = format_eta_hhmm(effective_s)
  local parts = {}

  if direction == "to_car" then
    local line = "От «" .. target.address .. "» до " .. veh.name .. " " .. mode_label
      .. " примерно " .. format_minutes_ru(effective_s) .. ", " .. format_distance_ru(route.distance_m)
    if eta then
      line = line .. ", будете на месте около " .. eta
    end
    parts[#parts + 1] = line
  else
    local line = veh.name .. " доедет до «" .. target.address .. "» "
    if mode ~= "driving" then
      line = "От " .. veh.name .. " до «" .. target.address .. "» " .. mode_label .. " "
    end
    line = line .. "примерно за " .. format_minutes_ru(effective_s) .. ", расстояние " .. format_distance_ru(route.distance_m)
    if eta then
      line = line .. ", прибытие около " .. eta
    end
    parts[#parts + 1] = line
  end

  if mode == "driving" and route.in_traffic_s then
    local extra = route.in_traffic_s - route.duration_s
    if extra >= 60 then
      parts[#parts + 1] = "пробки добавляют примерно " .. format_minutes_ru(extra)
    end
  end

  if mode == "transit" and route.transfers then
    if route.transfers == 0 then
      parts[#parts + 1] = "без пересадок"
    else
      parts[#parts + 1] = "пересадок: " .. tostring(math.floor(route.transfers))
    end
  end

  if direction == "from_car" and mode == "driving" then
    local s = type(tlm.sensors) == "table" and tlm.sensors or {}
    local ev_range = to_num(s.vcu_remainingMileageReal) or to_num(s.vcu_remainingMileage)
    local fuel_range = to_num(s.fuel_range_km)
    local dist_km = route.distance_m / 1000
    if ev_range or fuel_range then
      local total_range = (ev_range or 0) + (fuel_range or 0)
      if dist_km > total_range then
        parts[#parts + 1] = "внимание: общего запаса хода " .. fmt_num(total_range, 0) .. " километров может не хватить"
      elseif ev_range and dist_km > ev_range and fuel_range and fuel_range > 0 then
        parts[#parts + 1] = "запаса хода на электричестве " .. fmt_num(ev_range, 0) .. " километров не хватит, потребуется топливо"
      else
        parts[#parts + 1] = "запаса хода достаточно"
      end
    end
  end

  return table.concat(parts, ". ") .. "."
end

local function handle_nearby_action(args)
  args = type(args) == "table" and args or {}
  local query = trim(args.query)
  if query == "" then
    return "Укажите, что искать рядом с машиной, например зарядную станцию, АЗС или мойку."
  end
  local limit = math.floor(clamp(to_num(args.limit) or 3, 1, 5))

  local veh, _, car_lat, car_lon, gerr = get_vehicle_gps_and_telemetry(args.vehicle)
  if gerr then return gerr end

  local items, serr = ymaps_search_items(query, car_lon, car_lat, "0.08,0.08", 10)
  if serr then return serr end
  if not items or #items == 0 then
    return "Рядом с " .. veh.name .. " ничего не найдено по запросу «" .. query .. "»."
  end

  for _, it in ipairs(items) do
    it.dist_m = haversine_m(car_lat, car_lon, it.lat, it.lon)
  end
  table.sort(items, function(a, b) return a.dist_m < b.dist_m end)

  local lines = {}
  local count = math.min(limit, #items)
  for i = 1, count do
    local it = items[i]
    local desc = it.title
    if it.address ~= "" and it.address ~= it.title then
      desc = desc .. ", " .. it.address
    end
    lines[#lines + 1] = desc .. " — примерно " .. format_distance_ru(it.dist_m)
  end
  return "Рядом с " .. veh.name .. " нашёл: " .. table.concat(lines, "; ") .. "."
end

-- ============================================================================
-- Одноразовые голосовые напоминания о приезде автомобиля
-- ============================================================================

local function default_arrival_minutes()
  local n = to_num(jarvis.settings and jarvis.settings.default_arrival_minutes)
  if n and n >= 1 and n <= 60 then
    return math.floor(n + 0.5)
  end
  return DEFAULT_ARRIVAL_MINUTES
end

local function parse_place_kind(raw_place)
  local p = trim(raw_place)
  if p == "" then
    return "home", "дом"
  end
  local pn = norm(p)
  if pn == "дом" or pn == "домой" or pn == "дома" or pn == "до дома" or pn == "к дому" or pn == "от дома" then
    return "home", "дом"
  end
  if pn == "работа" or pn == "работу" or pn == "на работу" or pn == "до работы" or pn == "к работе" or pn == "с работы" or pn == "от работы" then
    return "work", "работа"
  end
  return "custom", p
end

local function place_labels(kind, target_address)
  if kind == "home" then
    return { to = "до дома", toward = "к дому", at = "у дома" }
  elseif kind == "work" then
    return { to = "до работы", toward = "к работе", at = "у работы" }
  end
  local quoted = "«" .. tostring(target_address or "") .. "»"
  return { to = "до " .. quoted, toward = "к " .. quoted, at = "у " .. quoted }
end

local function load_arrival_reminders()
  local raw = jarvis.store.get(STORE_ARRIVAL_REMINDERS)
  if type(raw) ~= "table" then return {} end
  local now = jarvis.now()
  local out = {}
  local changed = false
  for _, r in ipairs(raw) do
    if type(r) == "table" and type(r.vin) == "string" and r.vin ~= ""
      and to_num(r.target_lat) and to_num(r.target_lon)
      and to_num(r.minutes_before)
    then
      local exp = to_num(r.expires_at) or 0
      if exp == 0 or now < exp then
        out[#out + 1] = r
      else
        changed = true
      end
    else
      changed = true
    end
  end
  if changed then
    jarvis.store.set(STORE_ARRIVAL_REMINDERS, #out > 0 and out or nil)
  end
  return out
end

local function save_arrival_reminders(list)
  if type(list) ~= "table" or #list == 0 then
    jarvis.store.set(STORE_ARRIVAL_REMINDERS, nil)
  else
    jarvis.store.set(STORE_ARRIVAL_REMINDERS, list)
  end
end

local function stop_arrival_poll()
  state.arrival_poll_gen = state.arrival_poll_gen + 1
  state.arrival_backoff_ms = 0
end

local function compute_arrival_poll_delay_ms(reminders, any_offline)
  local best = 120000
  for _, r in ipairs(reminders) do
    local eta_s = to_num(r.last_eta_s)
    local lead_s = (to_num(r.minutes_before) or DEFAULT_ARRIVAL_MINUTES) * 60
    if eta_s then
      local margin_s = eta_s - lead_s
      local d
      if margin_s <= 120 then
        d = 30000
      elseif margin_s <= 420 then
        d = 45000
      elseif margin_s <= 900 then
        d = 60000
      elseif margin_s <= 1800 then
        d = 90000
      else
        d = 120000
      end
      if d < best then best = d end
    else
      if 60000 < best then best = 60000 end
    end
  end
  if any_offline and best < 120000 then
    best = 120000
  end
  return best
end

local function announce_arrival_reminder(r, effective_s)
  if not jarvis.say then return end
  local labels = place_labels(r.place_kind, r.target_address)
  local veh_name = tostring(r.vehicle_name or "Автомобиль")
  local text
  if effective_s and effective_s > 60 then
    local eta = format_eta_hhmm(effective_s)
    text = veh_name .. " подъезжает " .. labels.toward .. ": до прибытия примерно " .. format_minutes_ru(effective_s)
    if eta then
      text = text .. ", около " .. eta
    end
    text = text .. "."
  else
    text = veh_name .. " уже " .. labels.at .. "."
  end
  local msg = trim(r.message)
  if msg ~= "" then
    text = text .. " Напоминание: " .. msg .. "."
  end
  jarvis.say(text)
end

local start_arrival_poll

local function poll_arrival_reminders_once(gen)
  if gen ~= state.arrival_poll_gen then return end
  if not jarvis.timers or not jarvis.say then return end

  local reminders = load_arrival_reminders()
  if #reminders == 0 then
    stop_arrival_poll()
    return
  end

  if not (store_get_str(STORE_ACCESS) or store_get_str(STORE_REFRESH)) then
    jarvis.timers.after(120000, function() poll_arrival_reminders_once(gen) end)
    return
  end

  -- Группируем напоминания по VIN, чтобы делать один запрос телеметрии на машину
  local tlm_by_vin = {}
  local err_status_by_vin = {}
  local any_rate_limit_or_net_err = false
  local any_offline = false

  for _, r in ipairs(reminders) do
    if tlm_by_vin[r.vin] == nil and err_status_by_vin[r.vin] == nil then
      local tlm, status, terr = api_request("GET", "/vehicles/" .. jarvis.urlencode(r.vin) .. "/telemetry", nil, 12000)
      if terr then
        err_status_by_vin[r.vin] = status or 0
        if status == 429 or status == 0 or (status and status >= 500) then
          any_rate_limit_or_net_err = true
        end
      elseif type(tlm) == "table" then
        tlm_by_vin[r.vin] = tlm
        if tlm.online == false then
          any_offline = true
        end
      end
    end
  end

  local now = jarvis.now()
  local remaining = {}
  local to_announce = {}
  local changed = false

  for _, r in ipairs(reminders) do
    local tlm = tlm_by_vin[r.vin]
    local triggered = false
    local trigger_eta_s = nil

    if type(tlm) == "table" and type(tlm.gps) == "table" then
      local car_lat = to_num(tlm.gps.lat)
      local car_lon = to_num(tlm.gps.lon)
      if car_lat and car_lon and not (car_lat == 0 and car_lon == 0) then
        local target_lat = to_num(r.target_lat)
        local target_lon = to_num(r.target_lon)
        local straight_m = haversine_m(car_lat, car_lon, target_lat, target_lon)
        local lead_s = (to_num(r.minutes_before) or DEFAULT_ARRIVAL_MINUTES) * 60

        local moved_m = 999999
        if to_num(r.last_car_lat) and to_num(r.last_car_lon) then
          moved_m = haversine_m(car_lat, car_lon, to_num(r.last_car_lat), to_num(r.last_car_lon))
        end

        local last_route_at = to_num(r.last_route_at) or 0
        local last_eta_s = to_num(r.last_eta_s)
        local need_route = true
        if moved_m < 50 and last_eta_s and last_eta_s > (lead_s + 180) and (now - last_route_at) < ARRIVAL_ROUTE_REFRESH_MS then
          need_route = false
        end

        local effective_s = last_eta_s
        if straight_m <= 200 then
          effective_s = 30
          r.last_eta_s = effective_s
          r.last_dist_m = straight_m
          r.last_car_lat = car_lat
          r.last_car_lon = car_lon
          r.last_route_at = now
          changed = true
        elseif need_route then
          local route, rerr = ymaps_build_route(car_lon, car_lat, target_lon, target_lat, "driving")
          if not rerr and route then
            effective_s = route.in_traffic_s or route.duration_s
            r.last_eta_s = effective_s
            r.last_dist_m = route.distance_m
            r.last_car_lat = car_lat
            r.last_car_lon = car_lon
            r.last_route_at = now
            changed = true
          end
        end

        if effective_s and effective_s <= lead_s then
          triggered = true
          trigger_eta_s = effective_s
        end
      end
    end

    if triggered then
      to_announce[#to_announce + 1] = { reminder = r, eta_s = trigger_eta_s }
      changed = true
    else
      remaining[#remaining + 1] = r
    end
  end

  if changed then
    save_arrival_reminders(remaining)
  end

  for _, item in ipairs(to_announce) do
    announce_arrival_reminder(item.reminder, item.eta_s)
  end

  if gen ~= state.arrival_poll_gen then return end

  if #remaining == 0 then
    stop_arrival_poll()
    return
  end

  local delay_ms
  if any_rate_limit_or_net_err then
    local prev = state.arrival_backoff_ms
    if prev < 60000 then prev = 60000 else prev = math.min(300000, prev * 2) end
    state.arrival_backoff_ms = prev
    delay_ms = prev
  else
    state.arrival_backoff_ms = 0
    delay_ms = compute_arrival_poll_delay_ms(remaining, any_offline)
  end

  jarvis.timers.after(delay_ms, function()
    poll_arrival_reminders_once(gen)
  end)
end

start_arrival_poll = function(initial_delay_ms)
  if not jarvis.timers or not jarvis.say then return end
  state.arrival_poll_gen = state.arrival_poll_gen + 1
  state.arrival_backoff_ms = 0
  local gen = state.arrival_poll_gen
  local delay = initial_delay_ms or 30000
  jarvis.timers.after(delay, function()
    poll_arrival_reminders_once(gen)
  end)
end

local function init_arrival_reminders()
  local reminders = load_arrival_reminders()
  if #reminders > 0 then
    start_arrival_poll(15000)
  end
end

local function handle_arrival_reminder_action(args)
  args = type(args) == "table" and args or {}
  local op = norm(trim(args.op))
  if op == "" then op = "set" end

  if op == "status" or op == "list" then
    local reminders = load_arrival_reminders()
    if #reminders == 0 then
      return "Активных напоминаний о приезде автомобиля нет."
    end
    local lines = {}
    for _, r in ipairs(reminders) do
      local labels = place_labels(r.place_kind, r.target_address)
      local line = tostring(r.vehicle_name or "Автомобиль")
        .. " — за " .. format_minutes_ru((to_num(r.minutes_before) or DEFAULT_ARRIVAL_MINUTES) * 60)
        .. " " .. labels.to
      if to_num(r.last_eta_s) then
        line = line .. " (сейчас ехать примерно " .. format_minutes_ru(to_num(r.last_eta_s)) .. ")"
      end
      if trim(r.message) ~= "" then
        line = line .. ", напоминание: " .. trim(r.message)
      end
      lines[#lines + 1] = line
    end
    return "Активные напоминания о приезде: " .. table.concat(lines, "; ") .. "."
  end

  if op == "cancel" or op == "clear" or op == "delete" then
    local reminders = load_arrival_reminders()
    if #reminders == 0 then
      return "Активных напоминаний о приезде автомобиля нет."
    end
    local raw_place = trim(args.place)
    if raw_place == "" then
      save_arrival_reminders({})
      stop_arrival_poll()
      return "Все напоминания о приезде автомобиля отменены."
    end
    local kind, _ = parse_place_kind(raw_place)
    local pnorm = norm(raw_place)
    local kept = {}
    local removed = 0
    for _, r in ipairs(reminders) do
      local match = false
      if kind ~= "custom" and r.place_kind == kind then
        match = true
      elseif norm(r.target_address or ""):find(pnorm, 1, true) then
        match = true
      end
      if match then
        removed = removed + 1
      else
        kept[#kept + 1] = r
      end
    end
    if removed == 0 then
      return "Напоминаний о приезде для адреса «" .. raw_place .. "» не найдено."
    end
    save_arrival_reminders(kept)
    if #kept == 0 then
      stop_arrival_poll()
    end
    if kind == "home" then
      return "Напоминание о приезде автомобиля домой отменено."
    elseif kind == "work" then
      return "Напоминание о приезде автомобиля на работу отменено."
    end
    return "Напоминание о приезде автомобиля отменено."
  end

  if op ~= "set" then
    return "Укажите действие для напоминания: set, status или cancel."
  end

  if not jarvis.timers or not jarvis.say then
    return "Фоновые напоминания недоступны в этой версии YaJarvis."
  end

  local raw_place = trim(args.place or args.destination or args.to)
  local place_kind, place_input = parse_place_kind(raw_place)
  local place_query, perr = resolve_favorite_address(place_input)
  if perr then return perr end

  local mins = to_num(args.minutes_before)
  if not mins then
    mins = default_arrival_minutes()
  end
  mins = math.floor(clamp(mins, 1, 60) + 0.5)
  local lead_s = mins * 60
  local custom_msg = trim(args.message)

  local veh, _, car_lat, car_lon, gerr = get_vehicle_gps_and_telemetry(args.vehicle)
  if gerr then return gerr end

  local found, serr = ymaps_search_items(place_query, car_lon, car_lat, nil, 10)
  if serr then return serr end
  if not found or #found == 0 then
    return "Яндекс Карты не нашли адрес «" .. place_query .. "»."
  end
  local target = found[1]
  local labels = place_labels(place_kind, target.address)

  local straight_m = haversine_m(car_lat, car_lon, target.lat, target.lon)
  if straight_m <= 200 then
    return veh.name .. " уже находится " .. labels.at .. "."
  end

  local route, rerr = ymaps_build_route(car_lon, car_lat, target.lon, target.lat, "driving")
  if rerr then return rerr end

  local effective_s = route.in_traffic_s or route.duration_s
  local eta = format_eta_hhmm(effective_s)

  if effective_s <= 60 or route.distance_m <= 200 then
    return veh.name .. " уже находится " .. labels.at .. "."
  end

  if effective_s <= lead_s then
    local text = veh.name .. " уже подъезжает " .. labels.toward
      .. ": до прибытия примерно " .. format_minutes_ru(effective_s)
    if eta then
      text = text .. " (около " .. eta .. ")"
    end
    text = text .. ", это уже меньше указанных " .. format_minutes_ru(lead_s) .. "."
    return text
  end

  local now = jarvis.now()
  local reminders = load_arrival_reminders()
  local filtered = {}
  for _, r in ipairs(reminders) do
    local same = (r.vin == veh.vin) and (
      (place_kind ~= "custom" and r.place_kind == place_kind)
      or norm(r.target_address or "") == norm(target.address)
    )
    if not same then
      filtered[#filtered + 1] = r
    end
  end
  while #filtered >= ARRIVAL_MAX_REMINDERS do
    table.remove(filtered, 1)
  end

  local new_rem = {
    id = uuid_v4(),
    vin = veh.vin,
    vehicle_name = veh.name,
    place_kind = place_kind,
    target_address = target.address,
    target_lat = target.lat,
    target_lon = target.lon,
    minutes_before = mins,
    message = custom_msg ~= "" and custom_msg or nil,
    created_at = now,
    expires_at = now + ARRIVAL_REMINDER_TTL_MS,
    last_eta_s = effective_s,
    last_dist_m = route.distance_m,
    last_car_lat = car_lat,
    last_car_lon = car_lon,
    last_route_at = now,
  }
  filtered[#filtered + 1] = new_rem
  save_arrival_reminders(filtered)

  local initial_delay = compute_arrival_poll_delay_ms(filtered, false)
  start_arrival_poll(initial_delay)

  local reply = "Хорошо, сообщу, когда " .. veh.name .. " будет примерно за "
    .. format_minutes_ru(lead_s) .. " " .. labels.to .. "."
  if custom_msg ~= "" then
    reply = reply .. " Напоминание: " .. custom_msg .. "."
  end
  reply = reply .. " Сейчас ехать примерно " .. format_minutes_ru(effective_s)
  if eta then
    reply = reply .. ", прибытие около " .. eta
  end
  return reply .. "."
end

-- ============================================================================
-- Отправка команд и отслеживание результата
-- ============================================================================

local function schedule_command_poll(vin, command_id, done_phrase)
  if jarvis.settings and jarvis.settings.announce_result == false then
    return
  end
  if not jarvis.timers or not jarvis.say then
    return
  end
  local delays = { 4000, 5000, 6000, 8000 }
  local step = 1

  local function poll_once()
    local data, _, err = api_request(
      "GET",
      "/vehicles/" .. jarvis.urlencode(vin) .. "/commands/" .. jarvis.urlencode(command_id),
      nil,
      8000
    )
    if not err and type(data) == "table" then
      local st = tostring(data.status or "")
      if st == "completed" then
        jarvis.say(done_phrase)
        return
      elseif st == "failed" or st == "no_response" or st == "expired" then
        local reason = type(data.result) == "table" and tostring(data.result.reason or "") or ""
        if st == "no_response" or st == "expired" then
          jarvis.say("Автомобиль не ответил на команду.")
        elseif reason ~= "" then
          jarvis.say("Команда не выполнена: " .. reason .. ".")
        else
          jarvis.say("Не удалось выполнить команду на автомобиле.")
        end
        return
      end
    end
    step = step + 1
    if step <= #delays then
      jarvis.timers.after(delays[step], poll_once)
    end
  end

  jarvis.timers.after(delays[1], poll_once)
end

local function send_vehicle_command(veh, payload, sent_desc, done_phrase)
  local cid = uuid_v4()
  payload.command_id = cid
  local _, _, err = api_request(
    "POST",
    "/vehicles/" .. jarvis.urlencode(veh.vin) .. "/command",
    payload,
    12000
  )
  if err then
    return "Не удалось отправить команду: " .. err
  end
  schedule_command_poll(veh.vin, cid, done_phrase)
  return "Отправил команду на " .. veh.name .. ": " .. sent_desc .. "."
end

local function handle_control_action(action, vehicle_hint)
  action = trim(action)
  if action == "refresh" then
    action = "search_stop"
  end
  local meta = ACTION_LABELS[action]
  if not meta then
    return "Неизвестная команда управления: " .. action .. "."
  end
  if SENSITIVE_ACTIONS[action] and not (jarvis.settings and jarvis.settings.allow_unlock == true) then
    return "Команда «" .. meta.sent .. "» отключена из соображений безопасности. Разрешите её в настройках плагина Voyah."
  end
  local veh, err = resolve_vehicle(vehicle_hint, true)
  if err then return err end
  return send_vehicle_command(veh, { cmd = action }, meta.sent, meta.done)
end

local function handle_climate_action(args)
  args = type(args) == "table" and args or {}
  local mode = trim(args.mode)
  if mode == "" then mode = "temp" end
  if mode ~= "off" and mode ~= "temp" and mode ~= "rapid_heat" and mode ~= "rapid_cool" then
    return "Неверный режим климата. Доступно: temp, rapid_heat, rapid_cool или off."
  end
  local veh, err = resolve_vehicle(args.vehicle, true)
  if err then return err end

  if mode == "off" then
    return send_vehicle_command(
      veh,
      { cmd = "climate", mode = "off" },
      "выключить климат",
      "Климат в автомобиле выключен."
    )
  end

  local runtime = snap_runtime(args.runtime)
  local seat_fl = math.floor(clamp(to_num(args.seat_fl) or 0, -3, 3))
  local seat_fr = math.floor(clamp(to_num(args.seat_fr) or 0, -3, 3))
  local glass_heat = (mode ~= "rapid_cool") and (args.glass_heat == true)

  local payload = {
    cmd = "climate",
    mode = mode,
    glass_heat = glass_heat,
    seat_fl = seat_fl,
    seat_fr = seat_fr,
    runtime = runtime,
  }

  local desc_parts = {}
  if mode == "temp" then
    local temp = snap_temp(args.temp)
    payload.temp = temp
    desc_parts[#desc_parts + 1] = "климат " .. fmt_num(temp, 1) .. " градусов на " .. tostring(runtime) .. " минут"
  elseif mode == "rapid_heat" then
    desc_parts[#desc_parts + 1] = "быстрый прогрев на " .. tostring(runtime) .. " минут"
  elseif mode == "rapid_cool" then
    desc_parts[#desc_parts + 1] = "быстрое охлаждение на " .. tostring(runtime) .. " минут"
  end

  if glass_heat then
    desc_parts[#desc_parts + 1] = "обогрев стёкол"
  end
  if seat_fl > 0 then
    desc_parts[#desc_parts + 1] = "подогрев водительского сиденья уровень " .. tostring(seat_fl)
  elseif seat_fl < 0 then
    desc_parts[#desc_parts + 1] = "вентиляция водительского сиденья уровень " .. tostring(-seat_fl)
  end
  if seat_fr > 0 then
    desc_parts[#desc_parts + 1] = "подогрев пассажирского сиденья уровень " .. tostring(seat_fr)
  elseif seat_fr < 0 then
    desc_parts[#desc_parts + 1] = "вентиляция пассажирского сиденья уровень " .. tostring(-seat_fr)
  end

  local desc = table.concat(desc_parts, ", ")
  return send_vehicle_command(veh, payload, desc, "Климат в автомобиле включён.")
end

local function handle_charge_action(args)
  args = type(args) == "table" and args or {}
  local op = trim(args.op)
  if op ~= "start_now" and op ~= "stop" and op ~= "schedule" and op ~= "schedule_cancel" then
    return "Укажите действие зарядки: start_now, stop, schedule или schedule_cancel."
  end
  local veh, err = resolve_vehicle(args.vehicle, true)
  if err then return err end

  if op == "stop" then
    return send_vehicle_command(
      veh,
      { cmd = "charge", op = "stop" },
      "остановить зарядку",
      "Зарядка автомобиля остановлена."
    )
  elseif op == "schedule_cancel" then
    return send_vehicle_command(
      veh,
      { cmd = "charge", op = "schedule_cancel" },
      "отменить расписание зарядки",
      "Расписание зарядки отменено."
    )
  elseif op == "start_now" then
    local max_soc = math.floor(clamp(to_num(args.max_soc) or 80, 50, 100))
    return send_vehicle_command(
      veh,
      { cmd = "charge", op = "start_now", max_soc = max_soc },
      "запустить зарядку до " .. tostring(max_soc) .. " процентов",
      "Зарядка автомобиля запущена."
    )
  else
    local start_t = valid_hhmm(args.start)
    local end_t = valid_hhmm(args["end"])
    if not start_t or not end_t then
      return "Для расписания зарядки укажите время начала и окончания в формате ЧЧ:ММ."
    end
    local max_soc = math.floor(clamp(to_num(args.max_soc) or 80, 50, 100))
    local cycle = args.cycle ~= false
    return send_vehicle_command(
      veh,
      {
        cmd = "charge",
        op = "schedule",
        start = start_t,
        ["end"] = end_t,
        max_soc = max_soc,
        cycle = cycle,
      },
      "запланировать зарядку с " .. start_t .. " до " .. end_t .. " до " .. tostring(max_soc) .. " процентов",
      "Расписание зарядки установлено."
    )
  end
end

-- ============================================================================
-- Обновление статуса карточки в панели
-- ============================================================================

local function update_panel_status()
  local tok = store_get_str(STORE_ACCESS) or store_get_str(STORE_REFRESH)
  if tok then
    local cached = jarvis.store.get(STORE_VEHICLES)
    local sel = trim(jarvis.settings and jarvis.settings.vin)
    if sel == "" then sel = store_get_str(STORE_VIN) or "" end
    if type(cached) == "table" and #cached > 0 then
      local label = cached[1].name
      for _, v in ipairs(cached) do
        if sel ~= "" and norm(v.vin) == norm(sel) then
          label = v.name
          break
        end
      end
      jarvis.status("Подключено: " .. label)
    else
      jarvis.status("Подключено к TweaksRemote")
    end
  else
    jarvis.status("Не выполнен вход — нажмите «Войти»")
  end
end

-- ============================================================================
-- Кнопки панели управления (panel_action)
-- ============================================================================

local function handle_panel_action(req)
  req = type(req) == "table" and req or {}
  local action = tostring(req.action or "")
  local step = tostring(req.step or "")
  local value = tostring(req.value or "")

  if action == "login" then
    if step == "verify-otp" then
      local ok_v, verr = verify_otp(value)
      if not ok_v then
        return { message = verr }
      end
      local me, merr = fetch_me(true)
      update_panel_status()
      if merr then
        return { message = "Вход подтверждён, но не удалось загрузить список машин: " .. merr }
      end
      local names = {}
      for _, v in ipairs(state.vehicles or {}) do
        names[#names + 1] = v.name .. " (" .. v.vin .. ")"
      end
      local user_lbl = tostring((me and me.username) or "")
      return {
        message = "Вход выполнен (" .. user_lbl .. "). Автомобили: "
          .. (#names > 0 and table.concat(names, ", ") or "не найдены") .. ".",
      }
    end

    -- Сначала проверим, жива ли текущая сессия
    if store_get_str(STORE_ACCESS) or store_get_str(STORE_REFRESH) then
      local me, merr = fetch_me(true)
      if not merr and type(me) == "table" then
        update_panel_status()
        local names = {}
        for _, v in ipairs(state.vehicles or {}) do
          names[#names + 1] = v.name .. " (" .. v.vin .. ")"
        end
        return {
          message = "Подключено: " .. tostring(me.username or "OK") .. ". Автомобили: "
            .. (#names > 0 and table.concat(names, ", ") or "не найдены") .. ".",
        }
      end
    end

    local u = trim(jarvis.settings and jarvis.settings.username)
    local p = tostring((jarvis.settings and jarvis.settings.password) or "")
    local res, lerr = login_with_credentials(u, p)
    if lerr then
      return { message = lerr }
    end
    if res and res.challenge then
      local mail = res.email ~= "" and (" (" .. res.email .. ")") or ""
      return {
        message = "На почту" .. mail .. " отправлен код подтверждения нового устройства.",
        prompt = {
          step = "verify-otp",
          type = "text",
          label = "Код из письма (6 цифр)",
        },
      }
    end

    local me, merr = fetch_me(true)
    update_panel_status()
    if merr then
      return { message = "Вход выполнен, но список автомобилей не загрузился: " .. merr }
    end
    local names = {}
    for _, v in ipairs(state.vehicles or {}) do
      names[#names + 1] = v.name .. " (" .. v.vin .. ")"
    end
    return {
      message = "Вход выполнен (" .. tostring(me.username or "") .. "). Автомобили: "
        .. (#names > 0 and table.concat(names, ", ") or "не найдены") .. ".",
    }
  end

  if action == "select-vehicle" then
    if step == "pick-vin" then
      local vin = trim(value)
      if vin == "" then
        return { message = "Автомобиль не выбран." }
      end
      jarvis.store.set(STORE_VIN, vin)
      update_panel_status()
      return { message = "Выбран автомобиль с VIN " .. vin .. "." }
    end
    local vehicles, verr = get_vehicles_list(true)
    if verr then return { message = verr } end
    if #vehicles == 0 then
      return { message = "В аккаунте TweaksRemote нет доступных автомобилей." }
    end
    local options = {}
    for _, v in ipairs(vehicles) do
      options[#options + 1] = {
        value = v.vin,
        label = v.name .. " (" .. v.vin .. ")",
      }
    end
    return {
      prompt = {
        step = "pick-vin",
        type = "select",
        label = "Выберите автомобиль по умолчанию",
        options = options,
      },
    }
  end

  if action == "status" then
    return { message = get_vehicle_status("summary", nil) }
  end

  if action == "logout" then
    local rt = store_get_str(STORE_REFRESH)
    if rt then
      local ok_enc, body = pcall(jarvis.json.encode, { refresh_token = rt })
      if ok_enc then
        raw_fetch("POST", "/auth/logout", {
          headers = { ["Content-Type"] = "application/json" },
          body = body,
          timeout_ms = 5000,
        })
      end
    end
    stop_arrival_poll()
    save_arrival_reminders({})
    clear_session()
    update_panel_status()
    return { message = "Вы вышли из аккаунта TweaksRemote." }
  end

  return { message = "Неизвестное действие." }
end

-- ============================================================================
-- Быстрые голосовые команды (точные фразы без перехвата чужих запросов)
-- ============================================================================

local FAST_COMMANDS = {
  ["статус машины"] = function() return get_vehicle_status("summary", nil) end,
  ["статус автомобиля"] = function() return get_vehicle_status("summary", nil) end,
  ["состояние машины"] = function() return get_vehicle_status("summary", nil) end,
  ["заряд машины"] = function() return get_vehicle_status("battery", nil) end,
  ["заряд автомобиля"] = function() return get_vehicle_status("battery", nil) end,
  ["температура в машине"] = function() return get_vehicle_status("climate", nil) end,
  ["давление в шинах"] = function() return get_vehicle_status("tires", nil) end,
  ["закрой машину"] = function() return handle_control_action("door_lock", nil) end,
  ["запри машину"] = function() return handle_control_action("door_lock", nil) end,
  ["закрой автомобиль"] = function() return handle_control_action("door_lock", nil) end,
  ["закрой окна в машине"] = function() return handle_control_action("windows_close", nil) end,
  ["закрой багажник"] = function() return handle_control_action("tailgate_close", nil) end,
  ["прогрей машину"] = function() return handle_climate_action({ mode = "rapid_heat" }) end,
  ["охлади машину"] = function() return handle_climate_action({ mode = "rapid_cool" }) end,
  ["включи климат в машине"] = function() return handle_climate_action({ mode = "temp" }) end,
  ["выключи климат в машине"] = function() return handle_climate_action({ mode = "off" }) end,
  ["обнови данные машины"] = function() return handle_control_action("refresh", nil) end,
  ["где машина"] = function() return get_vehicle_status("location", nil) end,
  ["где стоит машина"] = function() return get_vehicle_status("location", nil) end,
  ["где автомобиль"] = function() return get_vehicle_status("location", nil) end,
  ["адрес машины"] = function() return get_vehicle_status("location", nil) end,
  ["через сколько машина приедет домой"] = function() return handle_route_action({ place = "дом", direction = "from_car", mode = "driving" }) end,
  ["сколько ехать от машины до дома"] = function() return handle_route_action({ place = "дом", direction = "from_car", mode = "driving" }) end,
  ["через сколько машина приедет на работу"] = function() return handle_route_action({ place = "работа", direction = "from_car", mode = "driving" }) end,
  ["сколько ехать от машины до работы"] = function() return handle_route_action({ place = "работа", direction = "from_car", mode = "driving" }) end,
  ["ближайшая зарядка к машине"] = function() return handle_nearby_action({ query = "зарядная станция для электромобилей", limit = 3 }) end,
  ["ближайшая заправка к машине"] = function() return handle_nearby_action({ query = "АЗС", limit = 3 }) end,
  ["сообщи о приезде машины"] = function() return handle_arrival_reminder_action({ op = "set", place = "дом" }) end,
  ["сообщи о приезде машины домой"] = function() return handle_arrival_reminder_action({ op = "set", place = "дом" }) end,
  ["сообщи когда машина приедет домой"] = function() return handle_arrival_reminder_action({ op = "set", place = "дом" }) end,
  ["сообщи когда машина подъедет к дому"] = function() return handle_arrival_reminder_action({ op = "set", place = "дом" }) end,
  ["сообщи о приезде машины на работу"] = function() return handle_arrival_reminder_action({ op = "set", place = "работа" }) end,
  ["сообщи когда машина приедет на работу"] = function() return handle_arrival_reminder_action({ op = "set", place = "работа" }) end,
  ["сообщи когда машина подъедет к работе"] = function() return handle_arrival_reminder_action({ op = "set", place = "работа" }) end,
  ["отмени напоминание о приезде машины"] = function() return handle_arrival_reminder_action({ op = "cancel" }) end,
  ["статус напоминания о приезде машины"] = function() return handle_arrival_reminder_action({ op = "status" }) end,
}

local function match_minutes_suffix(tail)
  return tail == "минут" or tail == "минуты" or tail == "минуту"
end

local function match_arrival_fast_command(text)
  if type(text) ~= "string" then return nil end
  local num, tail
  num, tail = text:match("^сообщи о приезде машины за (%d+) (%S+)$")
  if not num then
    num, tail = text:match("^сообщи о приезде автомобиля за (%d+) (%S+)$")
  end
  if num and match_minutes_suffix(tail) then
    return handle_arrival_reminder_action({ op = "set", place = "дом", minutes_before = tonumber(num) })
  end

  num, tail = text:match("^сообщи о приезде машины домой за (%d+) (%S+)$")
  if not num then
    num, tail = text:match("^сообщи о приезде машины к дому за (%d+) (%S+)$")
  end
  if num and match_minutes_suffix(tail) then
    return handle_arrival_reminder_action({ op = "set", place = "дом", minutes_before = tonumber(num) })
  end

  num, tail = text:match("^сообщи о приезде машины на работу за (%d+) (%S+)$")
  if not num then
    num, tail = text:match("^сообщи о приезде машины к работе за (%d+) (%S+)$")
  end
  if num and match_minutes_suffix(tail) then
    return handle_arrival_reminder_action({ op = "set", place = "работа", minutes_before = tonumber(num) })
  end
  return nil
end

-- ============================================================================
-- Экспорт плагина
-- ============================================================================

return {
  init = function()
    update_panel_status()
    init_arrival_reminders()
  end,

  configure = function()
    state.vehicles = nil
    state.vehicles_at = 0
    update_panel_status()
  end,

  on_uninstall = function()
    stop_arrival_poll()
    save_arrival_reminders({})
    local rt = store_get_str(STORE_REFRESH)
    if rt then
      local ok_enc, body = pcall(jarvis.json.encode, { refresh_token = rt })
      if ok_enc then
        raw_fetch("POST", "/auth/logout", {
          headers = { ["Content-Type"] = "application/json" },
          body = body,
          timeout_ms = 3000,
        })
      end
    end
  end,

  panel_action = handle_panel_action,

  command = function(text)
    local fn = FAST_COMMANDS[text]
    if fn then
      return fn()
    end
    return match_arrival_fast_command(text)
  end,

  tools = {
    {
      name = "voyah_get_status",
      description = "Получить информацию и телеметрию автомобиля Voyah через TweaksRemote и Яндекс Карты: заряд батареи, запас хода, топливо, температура в салоне и на улице, статус климата, закрыты ли двери, замки, багажник, окна и люк, режим охраны, давление и температура шин, пробег, текущий адрес по Яндекс Картам и GPS.",
      parameters = {
        type = "object",
        properties = {
          section = {
            type = "string",
            enum = { "summary", "battery", "fuel", "climate", "security", "tires", "location", "all" },
            description = "Какой раздел вернуть: summary — краткая сводка (по умолчанию), battery — батарея и зарядка, fuel — топливо, climate — температуры и климат, security — замки, двери, окна, люк и охрана, tires — давление и температура шин, location — пробег и GPS, all — полная сводка.",
          },
          vehicle = {
            type = "string",
            description = "Необязательное имя или VIN автомобиля, если в аккаунте их несколько.",
          },
        },
      },
      handler = function(args)
        args = type(args) == "table" and args or {}
        return get_vehicle_status(args.section or "summary", args.vehicle)
      end,
    },
    {
      name = "voyah_control",
      description = "Отправить команду управления автомобилем Voyah: запереть или отпереть двери, открыть или закрыть багажник, окна и люк, проветрить салон, включить или выключить охрану, помигать аварийкой, найти машину сигналом и фарами, бесключевой запуск или обновить телеметрию.",
      parameters = {
        type = "object",
        properties = {
          action = {
            type = "string",
            enum = {
              "door_lock",
              "door_unlock",
              "tailgate_open",
              "tailgate_close",
              "windows_open",
              "windows_close",
              "windows_vent",
              "sunroof_open",
              "sunroof_close",
              "sunroof_vent",
              "sentry_on",
              "sentry_off",
              "hazard_on",
              "search_start",
              "search_stop",
              "keyless_start",
              "refresh",
            },
            description = "Действие для автомобиля.",
          },
          vehicle = {
            type = "string",
            description = "Необязательное имя или VIN автомобиля.",
          },
        },
        required = { "action" },
      },
      handler = function(args)
        args = type(args) == "table" and args or {}
        return handle_control_action(args.action, args.vehicle)
      end,
    },
    {
      name = "voyah_climate",
      description = "Управлять климатом автомобиля Voyah: включить обогрев или охлаждение, задать точную температуру (15.5–31 °C), длительность (10–60 мин), подогрев или вентиляцию передних сидений, обогрев стёкол, либо выключить климат.",
      parameters = {
        type = "object",
        properties = {
          mode = {
            type = "string",
            enum = { "temp", "rapid_heat", "rapid_cool", "off" },
            description = "Режим климата: temp — заданная температура, rapid_heat — быстрый прогрев, rapid_cool — быстрое охлаждение, off — выключить климат.",
          },
          temp = {
            type = "number",
            description = "Целевая температура в градусах Цельсия от 15.5 до 31.0 с шагом 0.5 (только для mode=temp).",
          },
          runtime = {
            type = "integer",
            enum = { 10, 15, 20, 30, 45, 60 },
            description = "Время работы климата в минутах: 10, 15, 20, 30, 45 или 60.",
          },
          seat_fl = {
            type = "integer",
            description = "Водительское сиденье: 1..3 — подогрев, -1..-3 — вентиляция, 0 — выключено.",
          },
          seat_fr = {
            type = "integer",
            description = "Переднее пассажирское сиденье: 1..3 — подогрев, -1..-3 — вентиляция, 0 — выключено.",
          },
          glass_heat = {
            type = "boolean",
            description = "Включить обогрев стёкол (используется при прогреве или заданной температуре).",
          },
          vehicle = {
            type = "string",
            description = "Необязательное имя или VIN автомобиля.",
          },
        },
        required = { "mode" },
      },
      handler = function(args)
        return handle_climate_action(args)
      end,
    },
    {
      name = "voyah_charge",
      description = "Управлять зарядкой автомобиля Voyah: начать зарядку сейчас с ограничением процента, остановить зарядку, задать расписание зарядки по времени или отменить расписание.",
      parameters = {
        type = "object",
        properties = {
          op = {
            type = "string",
            enum = { "start_now", "stop", "schedule", "schedule_cancel" },
            description = "Операция зарядки: start_now — начать сейчас, stop — остановить, schedule — задать расписание, schedule_cancel — отменить расписание.",
          },
          max_soc = {
            type = "integer",
            description = "Лимит заряда батареи в процентах (от 50 до 100, по умолчанию 80).",
          },
          start = {
            type = "string",
            description = "Время начала зарядки в формате ЧЧ:ММ (для op=schedule).",
          },
          ["end"] = {
            type = "string",
            description = "Время окончания зарядки в формате ЧЧ:ММ (для op=schedule).",
          },
          cycle = {
            type = "boolean",
            description = "Повторять расписание ежедневно (по умолчанию true, для op=schedule).",
          },
          vehicle = {
            type = "string",
            description = "Необязательное имя или VIN автомобиля.",
          },
        },
        required = { "op" },
      },
      handler = function(args)
        return handle_charge_action(args)
      end,
    },
    {
      name = "voyah_route",
      description = "Построить маршрут по Яндекс Картам с учётом пробок от текущего местоположения автомобиля Voyah до указанного адреса (или от адреса до машины): время в пути, расчётное время прибытия, расстояние, задержка из-за пробок и проверка, хватит ли запаса хода. Поддерживает сохранённые адреса «дом» и «работа».",
      parameters = {
        type = "object",
        properties = {
          place = {
            type = "string",
            description = "Адрес или место назначения (или отправления при direction=to_car). Можно указать «дом» или «работа», если они заданы в настройках.",
          },
          direction = {
            type = "string",
            enum = { "from_car", "to_car" },
            description = "Направление: from_car — от машины к указанному адресу (по умолчанию, «через сколько машина приедет на ...»), to_car — от указанного адреса к машине («сколько идти/ехать до машины от ...»).",
          },
          mode = {
            type = "string",
            enum = { "driving", "walking", "transit", "bicycle", "scooter" },
            description = "Способ передвижения: driving — на машине (по умолчанию), walking — пешком, transit — общественный транспорт, bicycle — велосипед, scooter — самокат.",
          },
          vehicle = {
            type = "string",
            description = "Необязательное имя или VIN автомобиля.",
          },
        },
        required = { "place" },
      },
      handler = function(args)
        return handle_route_action(args)
      end,
    },
    {
      name = "voyah_nearby",
      description = "Найти ближайшие места рядом с текущим местоположением автомобиля Voyah по Яндекс Картам: зарядные станции для электромобилей (ЭЗС), АЗС, автомойки, шиномонтаж, парковки, магазины, кафе и любые другие объекты.",
      parameters = {
        type = "object",
        properties = {
          query = {
            type = "string",
            description = "Что искать рядом с машиной, например «зарядная станция для электромобилей», «АЗС», «автомойка», «парковка».",
          },
          limit = {
            type = "integer",
            description = "Сколько ближайших результатов вернуть (от 1 до 5, по умолчанию 3).",
          },
          vehicle = {
            type = "string",
            description = "Необязательное имя или VIN автомобиля.",
          },
        },
        required = { "query" },
      },
      handler = function(args)
        return handle_nearby_action(args)
      end,
    },
    {
      name = "voyah_arrival_reminder",
      description = "Поставить, проверить или отменить одноразовое голосовое напоминание о приезде автомобиля Voyah к дому, работе или указанному адресу за заданное число минут до прибытия (по умолчанию за 5 минут, место по умолчанию — дом). Например: «сообщи о приезде машины за 10 минут», «напомни поставить чайник, когда машина подъедет домой», «сообщи за 15 минут до приезда на работу».",
      parameters = {
        type = "object",
        properties = {
          op = {
            type = "string",
            enum = { "set", "status", "cancel" },
            description = "Действие: set — поставить напоминание (по умолчанию), status — проверить активные напоминания, cancel — отменить напоминание.",
          },
          place = {
            type = "string",
            description = "Адрес назначения: «дом» (по умолчанию для op=set), «работа» или любой адрес. Для op=cancel оставьте пустым, чтобы отменить все напоминания.",
          },
          minutes_before = {
            type = "integer",
            description = "За сколько минут до прибытия сообщить (от 1 до 60, по умолчанию 5).",
          },
          message = {
            type = "string",
            description = "Необязательный текст напоминания, который колонка озвучит при подъезде машины (например, «поставить чайник»).",
          },
          vehicle = {
            type = "string",
            description = "Необязательное имя или VIN автомобиля.",
          },
        },
      },
      handler = function(args)
        return handle_arrival_reminder_action(args)
      end,
    },
  },
}
