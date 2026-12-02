module updater;

import bootstrap : downloadFile;
import config : APP_VERSION, appDataDir, exeDir;
import i18n : tr;
import std.algorithm.searching : canFind, endsWith, startsWith;
import std.array : replace, split;
import std.conv : to;
import std.digest : LetterCase, toHexString;
import std.digest.sha : SHA256;
import std.file : exists, mkdirRecurse, remove, thisExePath, write;
import std.json : JSONType, parseJSON;
import std.path : buildPath;
import std.process : Config, pipeProcess, Redirect, spawnProcess, wait;
import std.stdio : File;
import std.string : strip, toLower;

private enum string GithubLatestReleaseUrl =
    "https://api.github.com/repos/fixn0ll/shepot/releases/latest";

struct UpdateInfo {
    bool available;
    string latestTag;
    string setupUrl;
    string setupSha256;
    string exeUrl;
    string exeSha256;
    string htmlUrl;
}

private int[] parseVersionParts(string raw) {
    auto s = raw.strip();
    if (s.length > 0 && (s[0] == 'v' || s[0] == 'V')) s = s[1 .. $];
    foreach (i, c; s) {
        if (c == '-' || c == '+') {
            s = s[0 .. i];
            break;
        }
    }
    int[] parts;
    foreach (seg; s.split(".")) {
        auto clean = seg.strip();
        if (clean.length == 0) {
            parts ~= 0;
            continue;
        }
        try {
            parts ~= to!int(clean);
        } catch (Exception) {
            parts ~= 0;
        }
    }
    return parts;
}

bool isNewerVersion(string candidate, string current) {
    auto a = parseVersionParts(candidate);
    auto b = parseVersionParts(current);
    size_t n = a.length > b.length ? a.length : b.length;
    foreach (i; 0 .. n) {
        int av = i < a.length ? a[i] : 0;
        int bv = i < b.length ? b[i] : 0;
        if (av != bv) return av > bv;
    }
    return false;
}

bool isInstalledApp() {
    return exists(buildPath(exeDir(), "unins000.exe"));
}

string escapeCmdPath(string p) {
    return p.replace("%", "%%");
}

bool verifyFileSha256(string filePath, string expectedHex) {
    auto exp = expectedHex.strip().toLower();
    if (exp.length == 0) return true;
    try {
        SHA256 hash;
        hash.start();
        {
            auto f = File(filePath, "rb");
            foreach (ubyte[] chunk; f.byChunk(65536)) {
                hash.put(chunk);
            }
        }
        auto actual = toHexString!(LetterCase.lower)(hash.finish());
        return actual == exp;
    } catch (Exception) {
        return false;
    }
}

void cleanupStaleUpdateFiles() {
    auto dir = appDataDir();
    foreach (name; ["_ShepotSetup.exe", "_shepot_update.exe", "_apply_update.cmd"]) {
        auto p = buildPath(dir, name);
        try {
            if (exists(p)) remove(p);
        } catch (Exception) {
        }
    }
}

bool parseReleaseJson(string jsonText, string currentVersion, out UpdateInfo info) {
    auto root = parseJSON(jsonText);
    if (root.type != JSONType.object) return false;
    auto pTag = "tag_name" in root;
    if (pTag is null || pTag.type != JSONType.string || pTag.str.length == 0) return false;

    info.latestTag = pTag.str.strip();
    if (auto pHtml = "html_url" in root) {
        if (pHtml.type == JSONType.string) info.htmlUrl = pHtml.str;
    }
    if (auto pAssets = "assets" in root) {
        if (pAssets.type == JSONType.array) {
            foreach (asset; pAssets.array) {
                if (asset.type != JSONType.object) continue;
                auto pName = "name" in asset;
                auto pUrl = "browser_download_url" in asset;
                if (pName is null || pUrl is null) continue;
                if (pName.type != JSONType.string || pUrl.type != JSONType.string) continue;
                auto nl = pName.str.toLower();
                if (!nl.endsWith(".exe")) continue;

                string digestHex;
                if (auto pDig = "digest" in asset) {
                    if (pDig.type == JSONType.string) {
                        auto dl = pDig.str.strip().toLower();
                        if (dl.startsWith("sha256:")) digestHex = dl["sha256:".length .. $];
                    }
                }

                if (nl.canFind("setup")) {
                    info.setupUrl = pUrl.str;
                    info.setupSha256 = digestHex;
                } else if (nl == "shepot.exe") {
                    info.exeUrl = pUrl.str;
                    info.exeSha256 = digestHex;
                }
            }
        }
    }

    info.available = isNewerVersion(info.latestTag, currentVersion);
    return true;
}

bool checkLatestRelease(string currentVersion, out UpdateInfo info, out string err) {
    try {
        auto pipes = pipeProcess([
            "curl.exe", "-fsSL", "--max-time", "8",
            "-H", "Accept: application/vnd.github+json",
            "-H", "User-Agent: Shepot/" ~ APP_VERSION,
            GithubLatestReleaseUrl
        ], Redirect.stdout | Redirect.stderrToStdout | Redirect.stdin, null, Config.suppressConsole);
        pipes.stdin.close();

        char[] bodyBuf;
        ubyte[4096] chunk;
        while (true) {
            auto r = pipes.stdout.rawRead(chunk[]);
            if (r.length == 0) break;
            bodyBuf ~= cast(const(char)[]) r;
        }
        int rc = wait(pipes.pid);
        if (rc != 0 || bodyBuf.length == 0) {
            err = tr("Failed to check GitHub updates.", "Не удалось проверить обновления на GitHub.");
            return false;
        }
        if (!parseReleaseJson(cast(string) bodyBuf, currentVersion, info)) {
            err = tr("Unexpected response from GitHub API.", "Некорректный ответ GitHub API.");
            return false;
        }
        return true;
    } catch (Exception e) {
        err = e.msg;
        return false;
    }
}

private bool downloadAndVerify(string url, string dstPath, string expectedSha256, void delegate(int pct) onProgress, string failDlMsg, out string err) {
    if (!downloadFile(url, dstPath, onProgress)) {
        err = failDlMsg;
        return false;
    }
    if (!verifyFileSha256(dstPath, expectedSha256)) {
        try {
            if (exists(dstPath)) remove(dstPath);
        } catch (Exception) {
        }
        err = tr("Update checksum verification failed.", "Ошибка проверки контрольной суммы обновления.");
        return false;
    }
    return true;
}

bool downloadAndLaunchUpdate(const ref UpdateInfo info, void delegate(int pct) onProgress, out string err) {
    auto dataDir = appDataDir();
    mkdirRecurse(dataDir);

    if ((isInstalledApp() || info.exeUrl.length == 0) && info.setupUrl.length > 0) {
        auto setupPath = buildPath(dataDir, "_ShepotSetup.exe");
        if (!downloadAndVerify(info.setupUrl, setupPath, info.setupSha256, onProgress,
                tr("Failed to download installer.", "Не удалось скачать установщик."), err))
        {
            return false;
        }
        auto args = isInstalledApp()
            ? [setupPath, "/SILENT", "/CLOSEAPPLICATIONS", "/RESTARTAPPLICATIONS"]
            : [setupPath, "/CLOSEAPPLICATIONS", "/RESTARTAPPLICATIONS"];
        spawnProcess(args, null, Config.detached);
        return true;
    }

    if (info.exeUrl.length == 0) {
        err = tr("No shepot.exe asset found in release.", "В релизе не найден файл shepot.exe.");
        return false;
    }

    auto staged = buildPath(dataDir, "_shepot_update.exe");
    if (!downloadAndVerify(info.exeUrl, staged, info.exeSha256, onProgress,
            tr("Failed to download update.", "Не удалось скачать обновление."), err))
    {
        return false;
    }

    auto curExe = thisExePath();
    auto batPath = buildPath(dataDir, "_apply_update.cmd");
    auto escStaged = escapeCmdPath(staged);
    auto escCur = escapeCmdPath(curExe);
    auto script =
        "@echo off\r\n" ~
        "setlocal disabledelayedexpansion\r\n" ~
        "for /l %%i in (1,1,30) do (\r\n" ~
        "  copy /y \"" ~ escStaged ~ "\" \"" ~ escCur ~ "\" >nul 2>&1 && goto run\r\n" ~
        "  ping -n 2 127.0.0.1 >nul\r\n" ~
        ")\r\n" ~
        "exit /b 1\r\n" ~
        ":run\r\n" ~
        "del \"" ~ escStaged ~ "\" >nul 2>&1\r\n" ~
        "start \"\" \"" ~ escCur ~ "\"\r\n" ~
        "del \"%~f0\" >nul 2>&1\r\n";
    write(batPath, script);
    spawnProcess(["cmd.exe", "/c", batPath], null, Config.suppressConsole | Config.detached);
    return true;
}

unittest {
    assert(isNewerVersion("v0.1.3", "0.1.2"));
    assert(isNewerVersion("v1.0.0", "0.9.9"));
    assert(!isNewerVersion("v0.1.2", "0.1.2"));
    assert(!isNewerVersion("v0.1.1", "0.1.2"));

    UpdateInfo inf;
    auto sample = `{
        "tag_name": "v0.2.0",
        "html_url": "https://github.com/fixn0ll/shepot/releases/tag/v0.2.0",
        "assets": [
            {
                "name": "ShepotSetup.exe",
                "digest": "sha256:AABBCCDD",
                "browser_download_url": "https://example.com/ShepotSetup.exe"
            },
            {
                "name": "shepot.exe",
                "digest": "sha256:11223344",
                "browser_download_url": "https://example.com/shepot.exe"
            }
        ]
    }`;
    assert(parseReleaseJson(sample, "0.1.3", inf));
    assert(inf.available && inf.latestTag == "v0.2.0");
    assert(inf.setupUrl == "https://example.com/ShepotSetup.exe");
    assert(inf.setupSha256 == "aabbccdd");
    assert(inf.exeUrl == "https://example.com/shepot.exe");
    assert(inf.exeSha256 == "11223344");

    assert(parseReleaseJson(sample, "0.2.0", inf));
    assert(!inf.available);

    assert(escapeCmdPath(`C:\Users\%TEMP%\a & b!c\shepot.exe`) == `C:\Users\%%TEMP%%\a & b!c\shepot.exe`);

    import std.file : tempDir;
    auto tmpFile = buildPath(tempDir(), "shepot_sha_test.bin");
    scope (exit) if (exists(tmpFile)) remove(tmpFile);
    write(tmpFile, "abc");
    enum string shaAbc = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
    assert(verifyFileSha256(tmpFile, ""));
    assert(verifyFileSha256(tmpFile, shaAbc));
    assert(verifyFileSha256(tmpFile, "  BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD "));
    assert(!verifyFileSha256(tmpFile, "0000"));
}
