# Resources

`Info.plist` содержит метаданные bundle и LSUIElement=true (agent без Dock).
`AppIcon-source.svg` — исходник иконки приложения; `AppIcon.iconset` и `AppIcon.icns` собраны из него (в 16×16 точки убраны, иначе они сливаются). Тот же мотив рисует `StatusItemController.menuBarIcon()`.
Локализуемые строки лежат в `ru.lproj` и `en.lproj`.
Не добавлять privacy usage descriptions и entitlements для несуществующих функций.
Идентификатор `local.notchshelf.app` временный: перед распространением заменить своим reverse-DNS.
