# GigaCode CLI

**Windows 10 / 11 · x64 · CMD и PowerShell · GigaChat 4**

GigaCode работает в терминале из папки проекта. Попроси его разобраться в коде, найти причину ошибки, предложить правки и запустить тесты. В режиме **Request Review** можно посмотреть изменения и подтвердить действия. `Shift+Tab` переключает режим на **Turbo**.

[Последняя версия](https://github.com/supeston/GigaCode/releases/latest) · [Установщик](https://github.com/supeston/GigaCode/blob/main/install.ps1) · [Контрольные суммы](https://github.com/supeston/GigaCode/releases/latest/download/SHA256SUMS.txt)

## Установка одной командой

Выбери команду для своего терминала. Права администратора не нужны. Обе команды выполняют удалённый скрипт, поэтому сначала загляни в [install.ps1](https://github.com/supeston/GigaCode/blob/main/install.ps1).

**Командная строка (CMD)**

```cmd
powershell.exe -NoProfile -Command "irm https://raw.githubusercontent.com/supeston/GigaCode/main/install.ps1 | iex"
```

После установки открой новое окно CMD, чтобы команда `gigacode` стала доступна через PATH. В текущем окне можно запустить `"%LOCALAPPDATA%\GigaCode\bin\gigacode.exe"`.

**PowerShell**

```powershell
irm https://raw.githubusercontent.com/supeston/GigaCode/main/install.ps1 | iex
```

Скрипт проверит SHA-256 файлов, установит программу в `%LOCALAPPDATA%\GigaCode\bin`, добавит каталог в пользовательский PATH и создаст ярлык в меню «Пуск». Если используешь Windows Terminal, перезапусти его для появления профиля GigaCode.

## Первый запрос

1. Получи API-ключ Cloud.ru с доступом к GigaChat 4 в Foundation Models.
2. В папке проекта выполни `gigacode`. В чате введи `/key ТВОЙ_КЛЮЧ`. Также можно передать ключ через переменную окружения `CLOUD_RU_API_KEY`. Храни ключ вне репозитория.
3. Попробуй запрос «Найди, где обрабатываются ошибки сети, и предложи тест. Пока ничего не меняй».

Запросы и нужные модели фрагменты проекта отправляются в Cloud.ru. Проверь, что можешь передавать эти данные. Без ключа можно посмотреть локальную демонстрацию через `/demo`.

| Команда | Действие |
| --- | --- |
| `/help` | Команды и горячие клавиши |
| `/undo` | Откатить правки файлов после последней команды |
| `/compact` | Сжать историю длинного диалога |
| `/resume` | Вернуться к прошлой сессии или продолжить очередь |
| `Esc` | Остановить текущую генерацию или процесс |

## Скиллы и MCP

Для повторяющихся задач создай файл `%USERPROFILE%\.gigacode\skills\review\SKILL.md`.

```markdown
---
name: review
description: Проверка изменений перед коммитом
---
Изучи git diff. Для каждого риска укажи файл, строку и способ воспроизведения.
```

Выполни `/skills reload`, затем `/skills review` для следующего запроса. Список доступен по `/skills`.

Для подключения MCP открой `%USERPROFILE%\.gigacode\mcp\servers.json` после первого запуска. Добавь свой сервер в объект `mcpServers`, сохрани файл и выполни `/mcp reload`. Статус покажет `/mcp`.

```json
{
  "mcpServers": {
    "local": { "command": "node", "args": ["C:/tools/server.js"] }
  }
}
```

Замени путь на свой. Локальный сервер запускает код с твоими правами. Перед `/mcp trust` проверь команды и адреса в проектном `.gigacode/mcp.json`.

## Обновление и удаление

При запуске GigaCode проверяет релизы в фоне и кэширует результат на 12 часов. Когда появится зелёная подсказка, введи `/update` в чате или выполни `gigacode update` в PowerShell. Перезапусти CLI после установки.

Чтобы удалить программу, закрой GigaCode и выполни в PowerShell

```powershell
(Get-Content -Raw "$env:LOCALAPPDATA\GigaCode\uninstall.ps1") | iex
```

Настройки, ключи, история и расширения в `%USERPROFILE%\.gigacode` сохранятся. Установщик также принимает `-Update` для повторной установки последнего релиза и `-Uninstall` для удаления.

---

**Неофициальный проект сообщества.** GigaCode не аффилирован со Сбером или Cloud.ru. Сообщество создало проект как ориентир и знак поддержки развития GigaIDE в сторону полноценных агентских сред разработки.

Здесь публикуются установщик, документация и готовые релизы. Исходный код CLI не публикуется.
