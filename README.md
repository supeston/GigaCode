# GigaCode CLI

Терминальный AI-агент для кода на базе GigaChat 4 · Windows 10/11 (x64)

## Установка

**PowerShell (5.1 и 7+)**

```powershell
irm https://raw.githubusercontent.com/supeston/GigaCode/main/install.ps1 | iex
```

**Командная строка (CMD)**

```cmd
powershell -NoProfile -ExecutionPolicy Bypass -Command "irm https://raw.githubusercontent.com/supeston/GigaCode/main/install.ps1 | iex"
```

Права администратора не нужны. Скрипт ([install.ps1](https://github.com/supeston/GigaCode/blob/main/install.ps1)) проверяет `SHA-256` пакетов, добавляет `%LOCALAPPDATA%\GigaCode` в `PATH` и при повторном запуске не перекачивает `runtime`, если он уже актуален. В PowerShell `gigacode` работает сразу, в CMD при первой установке открой новое окно.

## Первый запуск

1. Получи API-ключ Cloud.ru с доступом к GigaChat 4 в Foundation Models.
2. В папке проекта запусти `gigacode` и введи `/key ТВОЙ_КЛЮЧ` (или задай `CLOUD_RU_API_KEY`).
3. Переключение режимов **Request Review** / **Turbo** — `Shift+Tab`, отмена — `Esc`.

Основные команды: `/help`, `/undo`, `/compact`, `/chats`, `/skills`, `/mcp`, `/settings`, `/usage`.

## Обновление и удаление

- **Обновление:** `/update` в чате, `gigacode update` в терминале или повторный запуск команды установки.
- **Удаление** (сохраняет `%USERPROFILE%\.gigacode` и `workspaces`):

**PowerShell**

```powershell
$env:GIGACODE_UNINSTALL=1; irm https://raw.githubusercontent.com/supeston/GigaCode/main/install.ps1 | iex
```

**Командная строка (CMD)**

```cmd
powershell -NoProfile -ExecutionPolicy Bypass -Command "$env:GIGACODE_UNINSTALL=1; irm https://raw.githubusercontent.com/supeston/GigaCode/main/install.ps1 | iex"
```

[Релизы](https://github.com/supeston/GigaCode/releases/latest) · [SHA256SUMS.txt](https://github.com/supeston/GigaCode/releases/latest/download/SHA256SUMS.txt)

---

Неофициальный проект сообщества, не аффилированный со Сбером или Cloud.ru. Здесь публикуются установщик, документация и релизы; исходный код CLI закрыт.
