# The update file

An app that is not installed from a store has no one to tell it about a new
version. With `github.update_file: true`, `publish --to github` uploads
`update.json` beside the APKs, and the app can read it at a fixed address:

```
https://github.com/<owner>/<repo>/releases/latest/download/update.json
```

"Latest" is the newest release that is neither a draft nor a prerelease. Use a
repository of its own for each app: with two apps in one repository, "latest"
belongs to whichever was published last.

```json
{
  "schema": 1,
  "packageName": "com.example.app",
  "versionName": "1.2.0",
  "versionCode": 12,
  "publishedAt": "2026-12-29T10:00:00.000Z",
  "signer": "3a7c...",
  "notes": {"en-US": "...", "ur": "..."},
  "files": [
    {
      "abis": ["arm64-v8a"],
      "versionCode": 2012,
      "minSdk": 24,
      "url": "https://github.com/me/app/releases/download/v1.2.0/app-arm64-v8a.apk",
      "size": 31560000,
      "sha256": "..."
    }
  ]
}
```

| Field | Meaning |
|---|---|
| `schema` | Raised when the format changes in a way old apps cannot read. An app should ignore a file with a higher number. |
| `versionCode` | The code you built with. |
| `files[].versionCode` | The code inside that APK. Flutter adds 1000, 2000 or 4000 to split APKs, so compare this one with the installed app. |
| `files[].abis` | Processors the APK is for; several for a universal APK. |
| `files[].minSdk` | Lowest Android version (API level) it installs on. |
| `signer` | SHA-256 of the signing certificate. |
| `notes` | Release notes by the language names you use in `changelogs`. |

What is said about the files is read from the files themselves.

## In the app

- Compare `files[].versionCode` with the installed code, for a file whose `abis`
  the phone supports and whose `minSdk` it meets.
- Check `sha256` of the download before installing. Android itself refuses an
  update that is signed with another key.
- The file is not signed. Whoever can write to the repository can change it.
- **Google Play does not allow an app to update itself from elsewhere.** Leave
  this feature out of the build you upload there.
