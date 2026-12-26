<p align="center">
  <img src="docs/logo/vscodroid.png" alt="Snow VS Code logo" width="180">
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Version-1.13.0-7c3aed?style=for-the-badge" alt="Version 1.13.0">
  <img src="https://img.shields.io/badge/Android-26%2B-3ddc84?style=for-the-badge&logo=android&logoColor=white" alt="Android 26+">
  <img src="https://img.shields.io/badge/License-MIT-blue?style=for-the-badge" alt="MIT License">
</p>

<h1 align="center">❄️ Snow VS Code</h1>

<p align="center">
  VS Code on Android with a Nix-on-Droid userland.
</p>

<p align="center">
  <a href="#english">🇺🇸 English</a> · <a href="#русский">🇷🇺 Русский</a> ·
  <a href="https://github.com/oversonv/snow-vscode/releases">Releases</a> ·
</p>

---

<a id="english"></a>

## 🇺🇸 English

Snow VS Code is a full VS Code-compatible IDE on Android, based on VSCodroid by Yudhi Armyndharis (MIT). The editor, terminal, and extensions run locally: the VS Code server, Node.js, Python, Git, OpenSSH, tmux, and native addons all live in the app's own Nix-on-Droid prefix (`/data/data/vscodroid.nixos/files/usr`), built from the vendored nix-on-droid fork for that prefix.

### Why Nix-on-Droid?

- **Real Nix model:** prefix under `files/usr`, home under `files/home`, login shell via proot (targetSdk 28).
- **Nix userland:** packages come from a seeded Nix profile (`nix-on-droid switch` manages `~/.config/nixpkgs/nix-on-droid.nix`).
- **Files app storage:** the app registers its own DocumentsProvider root ("Snow VS Code") in the system file picker, like Termux does.
- **Side by side:** package id `vscodroid.nixos` installs next to the original VSCodroid with no conflicts.

Not affiliated with Microsoft. VS Code is a trademark of Microsoft Corporation; the editor is built from Code - OSS under the MIT license.

### Quick start

1. Download `app-debug.apk` from [Releases](https://github.com/oversonv/snow-vscode/releases) and install it (the app targets the Termux exec model, so Play Protect may warn about the old target SDK — choose "Install anyway").
2. Launch the app. First run extracts the bootstrap and the VS Code server — give it a few minutes.
3. Open a terminal and manage packages with Nix:

```sh
nix search nixpkgs neofetch
nix-on-droid switch
```

### Building

For the build procedure (keystore workflow, package/bootstrap build, debug APK), see [`nix-build/FORK-NOTES.md`](nix-build/FORK-NOTES.md) and the workflows under `.github/workflows/`.

### Compatibility and security

The exec policy is identical to Termux (targetSdk 28, `termux-exec` preload), which is why this build is distributed as a direct APK instead of Google Play. Nix packages are verified by the Nix store (content-addressed paths, signed binary caches).

### Links

- [Upstream VSCodroid](https://github.com/rmyndharis/VSCodroid)
- [MIT License](LICENSE) · [Third-party notices](NOTICE.md)

---

<a id="русский"></a>

## 🇷🇺 Русский

Snow VS Code — это полноценная VS Code-среда на Android на базе VSCodroid от Yudhi Armyndharis (MIT). Редактор, терминал и расширения работают локально: сервер VS Code, Node.js, Python, Git, OpenSSH, tmux и нативные аддоны живут в собственном Nix-префиксе приложения (`/data/data/vscodroid.nixos/files/usr`), собранном из форка nix-on-droid под этот префикс.

### Чем отличается Nix-on-Droid?

- **Настоящая Nix-модель:** префикс в `files/usr`, домашняя папка в `files/home`, login-шелл через proot (targetSdk 28).
- **Nix-окружение:** пакеты приходят из засеянного Nix-профиля (`nix-on-droid switch` управляет `~/.config/nixpkgs/nix-on-droid.nix`).
- **Хранилище в Files:** приложение регистрирует собственный корень DocumentsProvider («Snow VS Code») в системном выборе файлов — как Termux.
- **Параллельно с оригиналом:** id пакета `vscodroid.nixos` ставится рядом с исходным VSCodroid без конфликтов.

Проект не аффилирован с Microsoft. VS Code — товарный знак Microsoft Corporation; редактор собран из Code - OSS под лицензией MIT.

### Быстрый старт

1. Скачайте `app-debug.apk` из [релизов](https://github.com/oversonv/snow-vscode/releases) и установите (приложение идёт по Termux-модели исполнения, поэтому Play Protect может ругнуться на старый target SDK — нажмите «Установить всё равно»).
2. Запустите приложение. Первый запуск распаковывает bootstrap и сервер VS Code — дайте ему несколько минут.
3. Откройте терминал и управляйте пакетами через Nix:

```sh
nix search nixpkgs neofetch
nix-on-droid switch
```

### Сборка

Процедура сборки (воркфлоу ключа, сборка пакетов/bootstrap, debug APK) — в [`nix-build/FORK-NOTES.md`](nix-build/FORK-NOTES.md) и воркфлоу в `.github/workflows/`.

### Совместимость и безопасность

Политика исполнения идентична Termux (targetSdk 28, preload `termux-exec`), поэтому сборка распространяется прямым APK, а не через Google Play. Пакеты Nix проверяются Nix store (content-addressed paths, подписанные бинарные кэши).

### Ссылки

- [Исходный VSCodroid](https://github.com/rmyndharis/VSCodroid)
- [Лицензия MIT](LICENSE) · [Сведения о сторонних компонентах](NOTICE.md)
