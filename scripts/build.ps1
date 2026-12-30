<#
.SYNOPSIS
    Проверяет манифест и собирает архив jarvis-plugin.zip для YaJarvis.
.EXAMPLE
    .\scripts\build.ps1
#>
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$pythonExe = (Get-Command python -ErrorAction Stop).Source
$distRoot = Join-Path $root 'dist'
$zipPath = Join-Path $distRoot 'jarvis-plugin.zip'

$luacCmd = Get-Command luac54, luac5.4, luac -ErrorAction SilentlyContinue | Select-Object -First 1
if ($luacCmd) {
    & $luacCmd.Source -p (Join-Path $root 'main.lua')
    if ($LASTEXITCODE -ne 0) { throw "Проверка синтаксиса Lua завершилась с ошибкой." }
    Write-Host "Lua syntax OK ($($luacCmd.Name))"
} else {
    Write-Warning "luac не найден в PATH — синтаксическая проверка Lua пропущена."
}

New-Item -ItemType Directory -Force -Path $distRoot | Out-Null
if (Test-Path $zipPath) { Remove-Item -Force $zipPath }

& $pythonExe -c @"
import json, os, re, stat, sys, zipfile

root = r'$root'
out = r'$zipPath'

manifest_path = os.path.join(root, 'plugin.json')
with open(manifest_path, 'r', encoding='utf-8') as f:
    m = json.load(f)

assert m.get('kind') == 'lua', 'kind must be lua'
assert m.get('api') == 1, 'api must be 1'
assert re.match(r'^[a-z0-9][a-z0-9-]{1,31}$', m.get('id', '')), 'invalid plugin id'
main_file = m.get('main', '')
assert main_file and os.path.isfile(os.path.join(root, main_file)), f'missing main file: {main_file}'

files = ['plugin.json', main_file]
icon = m.get('icon', '')
if icon.endswith('.svg'):
    icon_path = os.path.join(root, icon)
    assert os.path.isfile(icon_path), f'missing icon file: {icon}'
    assert os.path.getsize(icon_path) <= 16384, 'icon.svg exceeds 16 KB'
    with open(icon_path, 'r', encoding='utf-8') as f:
        svg = f.read()
    for bad in ('<script', 'javascript:', '<foreignObject', '<iframe', '<!ENTITY', '<!DOCTYPE'):
        assert bad.lower() not in svg.lower(), f'forbidden token in icon.svg: {bad}'
    files.append(icon)

with open(os.path.join(root, main_file), 'r', encoding='utf-8') as f:
    lua_src = f.read()

assert len(lua_src.encode('utf-8')) <= 512 * 1024, 'main.lua exceeds 512 KB'
for pat in (r'\bos\.', r'\bio\.', r'\bpackage\.', r'\bdebug\.', r'\bcoroutine\.', r'\bdofile\s*\(', r'\bloadfile\s*\(', r'\bcollectgarbage\s*\('):
    assert not re.search(pat, lua_src), f'forbidden Lua API matched: {pat}'

with zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED) as zf:
    for name in files:
        full = os.path.join(root, name)
        zi = zipfile.ZipInfo(name)
        zi.compress_type = zipfile.ZIP_DEFLATED
        zi.external_attr = (stat.S_IFREG | 0o644) << 16
        with open(full, 'rb') as f:
            zf.writestr(zi, f.read())

print(f'Packed {out} ({os.path.getsize(out)} bytes) with: {", ".join(files)}')
"@

if ($LASTEXITCODE -ne 0) { throw "Сборка jarvis-plugin.zip завершилась с ошибкой." }

$hash = (Get-FileHash -Algorithm SHA256 $zipPath).Hash.ToLower()
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[IO.File]::WriteAllLines((Join-Path $distRoot 'SHA256SUMS'), @("$hash  jarvis-plugin.zip"), $utf8NoBom)
Write-Host "SHA256: $hash  jarvis-plugin.zip"
