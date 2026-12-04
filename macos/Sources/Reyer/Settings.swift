import SwiftUI

/// Settings live in UserDefaults; the Settings window edits them with @AppStorage.
enum Pref {
    static let hwdec = "hwdec"
    static let resume = "resumePlayback"
    static let loop = "loopFile"
    static let autoplay = "autoplayNext"
    static let passthrough = "audioPassthrough"
    static let updates = "checkUpdates"
    static let language = "language"

    static func register() {
        UserDefaults.standard.register(defaults: [
            hwdec: true, resume: true, loop: false, autoplay: true, passthrough: false, updates: true, language: "system",
        ])
    }

    static var supportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Reyer")
    }
}

struct SettingsView: View {
    /// Set when shown from the dock: adds the File Info row, as on Windows.
    var fileInfo: (() -> Void)? = nil
    @AppStorage(Pref.language) private var language = "system"
    @AppStorage(Pref.resume) private var resume = true
    @AppStorage(Pref.autoplay) private var autoplay = true
    @AppStorage(Pref.loop) private var loop = false
    @AppStorage(Pref.hwdec) private var hwdec = true
    @AppStorage(Pref.passthrough) private var passthrough = false
    @AppStorage(Pref.updates) private var updates = true

    var body: some View {
        Form {
            if let fileInfo, !Player.shared.idle {
                Section {
                    Button(tr("File Info")) { fileInfo() }
                }
            }
            Section {
                Picker(tr("Language"), selection: $language) {
                    Text(tr("System")).tag("system")
                    Text("English").tag("en")
                    Text("Русский").tag("ru")
                    Text("Українська").tag("uk")
                }
            }
            Section(tr("Playback")) {
                Toggle(tr("Resume Where I Left Off"), isOn: $resume)
                Toggle(isOn: $autoplay) {
                    Text(tr("Play Next File in Folder"))
                    Text(tr("Continues with the next file when one ends"))
                }
                Toggle(isOn: $loop) {
                    Text(tr("Loop"))
                    Text(tr("Repeats the current video or track"))
                }
            }
            Section(tr("Video & Audio")) {
                Toggle(tr("Hardware Decoding"), isOn: $hwdec)
                Toggle(isOn: $passthrough) {
                    Text(tr("Surround Passthrough"))
                    Text(tr("Sends Dolby (incl. Atmos) and DTS (incl. DTS:X) untouched to an AV receiver or soundbar over HDMI. Only with such a device; volume is then set on the receiver."))
                }
            }
            Section {
                Toggle(isOn: $updates) {
                    Text(tr("Check for Updates"))
                    Text(tr("Looks for a new version on GitHub at startup"))
                }
            }
        }
        .formStyle(.grouped)
        .tint(.reyerAccent)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: [resume, autoplay, loop, hwdec, passthrough]) { Player.shared.applySettings() }
        .onChange(of: language) {
            // the player window redraws its strings on the next change; nudge it now
            Player.shared.objectWillChange.send()
        }
    }
}

// MARK: updates

/// Looks for a newer release with a macOS build and offers its page.
enum Updates {
    static func check() {
        guard UserDefaults.standard.bool(forKey: Pref.updates),
              let url = URL(string: "https://api.github.com/repos/reyjendiz/Reyer/releases/latest") else { return }
        URLSession.shared.dataTask(with: url) { data, _, _ in
            guard let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = json["tag_name"] as? String,
                  let page = (json["html_url"] as? String).flatMap(URL.init(string:)),
                  let assets = json["assets"] as? [[String: Any]],
                  assets.contains(where: { ($0["name"] as? String)?.hasSuffix("-macos.dmg") == true }) else { return }
            let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
            guard isNewer(tag, than: current) else { return }
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = String(format: tr("Version %@ is available"), tag.trimmingCharacters(in: CharacterSet(charactersIn: "v")))
                alert.addButton(withTitle: tr("Download"))
                alert.addButton(withTitle: tr("Later"))
                if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(page) }
            }
        }.resume()
    }

    /// "v2.1.0" is newer than "2.0.9", comparing numbers part by part.
    static func isNewer(_ tag: String, than current: String) -> Bool {
        let parts = { (s: String) in s.trimmingCharacters(in: CharacterSet(charactersIn: "v")).split(separator: ".").map { Int($0) ?? 0 } }
        let a = parts(tag), b = parts(current)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}

// MARK: language

/// The interface language: 0 English, 1 Russian, 2 Ukrainian.
private var uiLanguage: Int {
    let code = UserDefaults.standard.string(forKey: Pref.language) ?? "system"
    let lang = code == "system" ? (Locale.preferredLanguages.first ?? "en") : code
    return lang.hasPrefix("ru") ? 1 : lang.hasPrefix("uk") ? 2 : 0
}

/// The current language's version of an English UI string.
func tr(_ s: String) -> String {
    let l = uiLanguage
    guard l > 0, let t = strings[s] else { return s }
    return l == 1 ? t.0 : t.1
}

private let strings: [String: (String, String)] = [
    "Open…": ("Открыть…", "Відкрити…"),
    "Drop a video or audio file here": ("Перетащите сюда видео или аудио", "Перетягніть сюди відео чи аудіо"),
    "Playback": ("Воспроизведение", "Відтворення"),
    "Play": ("Воспроизвести", "Відтворити"),
    "Pause": ("Пауза", "Пауза"),
    "Next": ("Следующий", "Наступний"),
    "Previous": ("Предыдущий", "Попередній"),
    "Faster": ("Быстрее", "Швидше"),
    "Slower": ("Медленнее", "Повільніше"),
    "Normal Speed": ("Обычная скорость", "Звичайна швидкість"),
    "Speed": ("Скорость", "Швидкість"),
    "Add Subtitle File…": ("Добавить субтитры…", "Додати субтитри…"),
    "File Info": ("Информация о файле", "Інформація про файл"),
    "Float on Top": ("Поверх всех окон", "Поверх усіх вікон"),
    "Full Screen": ("Во весь экран", "На весь екран"),
    "Subtitles": ("Субтитры", "Субтитри"),
    "Audio": ("Аудио", "Аудіо"),
    "Audio Tracks": ("Аудиодорожки", "Аудіодоріжки"),
    "Track": ("Дорожка", "Доріжка"),
    "Off": ("Выкл.", "Вимк."),
    "Mute": ("Без звука", "Без звуку"),
    "Unmute": ("Включить звук", "Увімкнути звук"),
    "Audio Track": ("Аудиодорожка", "Аудіодоріжка"),
    "Settings": ("Настройки", "Налаштування"),
    "More": ("Ещё", "Ще"),
    "Muted": ("Звук выключен", "Звук вимкнено"),
    "Sound On": ("Звук включён", "Звук увімкнено"),
    "Volume": ("Громкость", "Гучність"),
    "Done": ("Готово", "Готово"),
    "Language": ("Язык", "Мова"),
    "System": ("Как в системе", "Як у системі"),
    "Resume Where I Left Off": ("Продолжать с места остановки", "Продовжувати з місця зупинки"),
    "Play Next File in Folder": ("Следующий файл в папке", "Наступний файл у теці"),
    "Continues with the next file when one ends": ("Когда файл закончится, начнётся следующий", "Коли файл закінчиться, почнеться наступний"),
    "Loop": ("Повтор", "Повтор"),
    "Repeats the current video or track": ("Повторяет текущее видео или трек", "Повторює поточне відео чи трек"),
    "Video & Audio": ("Видео и звук", "Відео та звук"),
    "Hardware Decoding": ("Аппаратное декодирование", "Апаратне декодування"),
    "Surround Passthrough": ("Передача объёмного звука", "Передача об'ємного звуку"),
    "Sends Dolby (incl. Atmos) and DTS (incl. DTS:X) untouched to an AV receiver or soundbar over HDMI. Only with such a device; volume is then set on the receiver.":
        ("Передаёт Dolby (вкл. Atmos) и DTS (вкл. DTS:X) без изменений на AV-ресивер или саундбар по HDMI. Только с таким устройством; громкость тогда регулируется на ресивере.",
         "Передає Dolby (вкл. Atmos) і DTS (вкл. DTS:X) без змін на AV-ресивер чи саундбар через HDMI. Лише з таким пристроєм; гучність тоді регулюється на ресивері."),
    "Check for Updates": ("Проверять обновления", "Перевіряти оновлення"),
    "Looks for a new version on GitHub at startup": ("Ищет новую версию на GitHub при запуске", "Шукає нову версію на GitHub під час запуску"),
    "Version %@ is available": ("Доступна версия %@", "Доступна версія %@"),
    "Download": ("Скачать", "Завантажити"),
    "Later": ("Позже", "Пізніше"),
    "Can't play this file": ("Не удаётся воспроизвести файл", "Не вдається відтворити файл"),
    "Protected iTunes files (.m4p) can't be played": ("Защищённые файлы iTunes (.m4p) воспроизвести нельзя", "Захищені файли iTunes (.m4p) відтворити не можна"),
    "No playable files": ("Нет файлов для воспроизведения", "Немає файлів для відтворення"),
    "File": ("Файл", "Файл"),
    "Format": ("Формат", "Формат"),
    "Size": ("Размер", "Розмір"),
    "Duration": ("Длительность", "Тривалість"),
    "Video": ("Видео", "Відео"),
    "Resolution": ("Разрешение", "Роздільність"),
    "Frame Rate": ("Частота кадров", "Частота кадрів"),
    "Color": ("Цвет", "Колір"),
    "Channels": ("Каналы", "Канали"),
    "Sample Rate": ("Частота дискретизации", "Частота дискретизації"),
    "Title": ("Название", "Назва"),
    "Artist": ("Исполнитель", "Виконавець"),
    "Album": ("Альбом", "Альбом"),
]
