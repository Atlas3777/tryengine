# tests/fixtures — ассеты сюиты

Фикстуры принадлежат движку, а не проекту игры. Тест, которому нужен файл, читает его
отсюда, поэтому `tools/agent/test.sh` проходит на чекауте без `game/`.

| Путь | Кто читает |
| --- | --- |
| `meta/*.meta` | `import_settings.das` — зеркало Import Settings на текстовых `.meta` |
| `content/sample.scene` | `scene_spawn.das` — документ сцены парсится и спавнится |
| `content/sample.prefab` | `asset_preview.das` — вид превью; спавн префаба проверяет `prefab_spawn.das` |
| `assets/logo.png` | `asset_preview.das` — превью изображения |
| `golden_gate.prefab` | `golden_gate.das` — авторский префаб моста |

`meta/*.meta` — обычный текст со своими guid, а не копии guid игровых ассетов. Превью в
`asset_preview.das` грузит ассет по guid, а в тесте guid равен нулю: пути `preview.ttf` и
`preview.glb` выбирают только вид превью и существующего файла не требуют.
