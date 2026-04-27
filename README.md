# NetworkSwitch (macOS menu bar)

Menubar-приложение для быстрого переключения сетевого адаптера между `DHCP` и `Manual`.

## Что реализовано

- Иконка в строке меню (кастомная `network` template icon).
- Отображение текущего IP в верхней строке меню.
- Выбор адаптера (`Wi-Fi` / `Ethernet`) через подпункт `Adapter`.
- Переключение в `DHCP`.
- Переключение в `Manual...` (ввод только `IP`, остальные параметры подставляются автоматически).
- Подпункт `Last Manual` с 5 последними manual-конфигурациями выбранного адаптера.
- Одноразовая настройка passwordless режима (`sudoers`) для переключения без ввода пароля каждый раз.
- Защита от запуска второго инстанса.

## Запуск (без Terminal окна)

```bash
cd /Users/dmitriilokhmanov/Documents/WORK/XCode/NETWORK_SWITCH
scripts/build_app.sh
open dist/NetworkSwitch.app
```

При первом переключении можно включить `passwordless`-режим (одноразовая настройка `sudoers`), чтобы потом не вводить пароль каждый раз.

## Запуск для разработки в консоли

```bash
swift run
```
