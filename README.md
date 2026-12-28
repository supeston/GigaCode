# GigaCode CLI

Терминальный агент для кода с выбором моделей и провайдеров · Windows 10/11 (x64)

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

1. Запусти `gigacode` в папке проекта и открой `/settings`. Клавишей `Tab` перейди в «Модели» и выбери «Добавить».
2. Введи адрес API и ключ. Для локального сервера без авторизации оставь ключ пустым. Используй HTTPS для удалённых серверов. Ключ хранится в `%USERPROFILE%\.gigacode\config.json` в зашифрованном виде через Windows DPAPI.
3. Проверь протокол и список моделей. Стрелки `←→` меняют протокол, ввод текста фильтрует список. `Space` переключает модель, `Ctrl+A` отмечает или снимает все видимые позиции. Если каталог закрыт, нажми `+` и введи точный ID. `Enter` сохраняет выбор.
4. В чате `/model` переключает доступные модели, `/effort` задаёт глубину рассуждений для выбранной модели. Команды появляются только при наличии выбора. При смене сервера следующий запрос передаёт ему текущую историю чата. Начать с пустого контекста можно через `/clear`.

Поддерживаются OpenAI Chat Completions и Responses, Anthropic Messages, Google GenAI и Interactions. Для совместимого шлюза укажи его базовый адрес вместе с префиксом пути. Для OpenAI и Anthropic обычно это `/v1`, для Google — `/v1beta`. При смене адреса введи ключ заново.

Для запуска из оболочки задай `GIGACODE_BASE_URL`, `GIGACODE_MODEL` и при необходимости `GIGACODE_API_KEY`. Протокол можно указать в `GIGACODE_PROTOCOL` (`chat`, `responses`, `anthropic`, `gemini` или `interactions`). Если раньше был задан только ключ, при первом запуске добавь подключение с адресом и моделью.

Переключение режимов **Request Review** / **Turbo** — `Shift+Tab`, отмена — `Esc`.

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

Неофициальный проект сообщества, не аффилированный с поставщиками моделей. Здесь публикуются установщик, документация и релизы; исходный код CLI закрыт.
