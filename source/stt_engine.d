module stt_engine;

import config : AppConfig;
import std.algorithm.searching : canFind;
import std.conv : to;
import std.math : fabs, sqrt;
import std.range : walkLength;
import std.string : strip;
import std.uni : toLower;
import std.utf : stride;

/// Частота дискретизации аудио, ожидаемая всеми STT-движками.
enum int SAMPLE_RATE = 16000;

/// Общий интерфейс движка распознавания речи.
interface SttEngine {
    bool initApi(const ref AppConfig cfg, out string err);
    bool loadModel(out string err);
    void unloadModel();
    bool isLoaded() const;
    string transcribe(
        const(float)[] samples,
        int* outRc = null,
        void function(int) nothrow onProgress = null,
        bool function() nothrow shouldAbort = null
    );
    string engineVersion();
    void close();

    string modelPath() const;
    void setModelPath(string path);
    void setLanguage(string lang);
    void setUseGpu(bool useGpu);
    bool useGpu() const;
    bool supportsGpu() const;
    bool supportsRemoteDownload() const;
}

/// Возвращает среднеквадратичную громкость (RMS) аудиосэмплов.
double calcRms(const(float)[] samples) {
    if (samples.length == 0) return 0.0;
    double sum = 0.0;
    foreach (s; samples) {
        sum += cast(double) s * cast(double) s;
    }
    return sqrt(sum / samples.length);
}

/// Проверяет, проходит ли запись порог длительности, громкости, пика и числа активных фреймов.
bool isSpeechValid(const(float)[] samples, double minDurationSec, double rmsThreshold) {
    double duration = cast(double) samples.length / SAMPLE_RATE;
    if (duration < minDurationSec) return false;
    if (calcRms(samples) < rmsThreshold) return false;

    double peak = 0.0;
    foreach (s; samples) {
        double a = fabs(cast(double) s);
        if (a > peak) peak = a;
    }
    if (peak < 0.018) return false;

    enum size_t FrameSamples = SAMPLE_RATE / 20; // 50 мс при 16 кГц
    double frameFloor = rmsThreshold > 0.005 ? rmsThreshold : 0.005;
    size_t voicedFrames = 0;
    for (size_t off = 0; off + FrameSamples <= samples.length; off += FrameSamples) {
        if (calcRms(samples[off .. off + FrameSamples]) >= frameFloor) {
            ++voicedFrames;
        }
    }
    return voicedFrames >= 2;
}

private string cleanHallucinationWord(string text) {
    enum string Punct = " \t\r\n.,!?;:-—…\"'«»()[]";
    auto lower = toLower(text.strip());
    dchar[] chars;
    foreach (dchar c; lower) chars ~= c;
    while (chars.length > 0 && Punct.canFind(chars[0])) chars = chars[1 .. $];
    while (chars.length > 0 && Punct.canFind(chars[$ - 1])) chars = chars[0 .. $ - 1];
    return to!string(chars);
}

/// Отсеивает типичные тихие галлюцинации-междометия (особенно у GigaAM на тишине).
bool isLowEnergyHallucination(string text, double rms) {
    if (rms >= 0.012) return false;
    auto clean = cleanHallucinationWord(text);
    if (clean.length == 0) return true;

    static immutable string[] noiseInterjections = [
        "ох", "ах", "эх", "ух", "ой", "эм", "хм", "мм",
        "а", "о", "э", "у", "и", "м",
        "uh", "um", "oh", "ah", "hm", "hmm", "mm",
    ];
    return noiseInterjections.canFind(clean);
}

/// Отсеивает типичные галлюцинации распознавателей на пустой/тихой речи.
bool isHallucination(string text) {
    auto t = text.strip().toLower();
    if (t.length == 0) return true;

    static immutable string[] phantoms = [
        "субтитры создавал",
        "субтитры делал",
        "редактор субтитров",
        "продолжение следует",
        "спасибо за просмотр",
        "подписывайтесь на канал",
        "[музыка]",
        "[аплодисменты]",
        "[тишина]",
        "(музыка)",
        "thank you for watching",
        "thanks for watching",
    ];
    foreach (p; phantoms) {
        if (t == p || (t.length <= p.length + 24 && t.canFind(p))) {
            return true;
        }
    }
    return false;
}

/// Возвращает хвост UTF-8 строки длиной не более maxChars символов.
string tailPreview(string text, size_t maxChars = 48) {
    size_t total = walkLength(text);
    if (total <= maxChars) return text;
    size_t skip = total - (maxChars - 1);
    size_t bytePos = 0;
    foreach (_; 0 .. skip) {
        bytePos += stride(text, bytePos);
    }
    return "…" ~ text[bytePos .. $];
}

unittest {
    float[4000] quiet = 0.0f;
    assert(!isSpeechValid(quiet[], 0.3, 0.005));

    float[8000] silent = 0.0001f;
    assert(!isSpeechValid(silent[], 0.3, 0.005));

    float[8000] loud = 0.05f;
    assert(isSpeechValid(loud[], 0.3, 0.005));

    // Постоянный фоновый шум микрофона должен отсекаться даже при низком rmsThreshold
    float[SAMPLE_RATE] hiss = 0.003f;
    assert(!isSpeechValid(hiss[], 0.3, 0.0015));

    // Единичный короткий клик на фоне тишины (< 2 активных фреймов) должен отсекаться
    float[SAMPLE_RATE] clickOnly = 0.0f;
    clickOnly[0 .. 200] = 0.15f;
    assert(!isSpeechValid(clickOnly[], 0.3, 0.0015));

    // Тихая, но реальная речь (>= 2 фрейма с достаточной амплитудой) проходит
    float[8000] quietSpeech = 0.0f;
    quietSpeech[0 .. 3200] = 0.025f;
    assert(isSpeechValid(quietSpeech[], 0.3, 0.005));

    assert(isHallucination("  Субтитры создавал DimaTorzok  "));
    assert(isHallucination("[Музыка]"));
    assert(!isHallucination("Привет, это тест диктовки."));
    assert(isLowEnergyHallucination("Ох.", 0.007));
    assert(isLowEnergyHallucination("Ах!", 0.009));
    assert(!isLowEnergyHallucination("Ох.", 0.03));
    assert(!isLowEnergyHallucination("Привет", 0.007));
    assert(tailPreview("Привет", 10) == "Привет");
    assert(tailPreview("Привет, мир!", 5) == "…мир!");
}
