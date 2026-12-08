// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only
//
// The JNI shim over transcribe.cpp (MIT) for Yank on Android. Its shape follows Hex's hexenglish.cpp (MIT,
// github.com/anomalyco/hex). Struct layouts and calls come from the headers at the pinned commit
// (docs/transcribe-cpp/include). Input is 16 kHz mono float32.
#include <jni.h>

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <atomic>
#include <mutex>
#include <new>
#include <string>
#include <vector>

#include "transcribe.h"
#include "transcribe/diarize.h"
#include "transcribe/parakeet.h"

// The jobs the person discarded, by the numbers Kotlin gave them. transcribe.cpp asks before each stretch it decodes. Only the
// latest few are kept: a job number is never used again, and a job is long finished by the time this many have come after it.
static std::mutex abandonedLock;
static std::vector<jlong> abandoned;
constexpr size_t kMaxAbandoned = 64;
// Why the last load failed, so the app can tell running out of memory from a file that cannot be used.
static std::atomic<int> failure{TRANSCRIBE_OK};

namespace {

constexpr int kMaxThreads = 4;
constexpr size_t kDiarizeFeedSamples = 16000 * 60;  // a minute of 16 kHz audio

struct Diarizer {
    transcribe_model *model = nullptr;
    transcribe_diarize_session *session = nullptr;
};

bool isAbandoned(jlong job) {
    std::lock_guard<std::mutex> hold(abandonedLock);
    return std::find(abandoned.begin(), abandoned.end(), job) != abandoned.end();
}

void abandon(jlong job) {
    std::lock_guard<std::mutex> hold(abandonedLock);
    abandoned.push_back(job);
    if (abandoned.size() > kMaxAbandoned) abandoned.erase(abandoned.begin());
}

// A Java string as standard UTF-8. GetStringUTFChars gives JNI's modified UTF-8, which writes a character outside the basic
// plane (an emoji) as two 3-byte surrogates that the engine cannot read, so the UTF-16 units are converted here. A lone
// surrogate becomes U+FFFD. Empty when the JVM could not give the characters; it then has an exception pending.
std::string toUtf8(JNIEnv *env, jstring text) {
    const jsize length = env->GetStringLength(text);
    const jchar *units = env->GetStringChars(text, nullptr);
    if (!units) return {};
    struct Release {
        JNIEnv *env;
        jstring text;
        const jchar *units;
        ~Release() { env->ReleaseStringChars(text, units); }
    } release{env, text, units};
    std::string out;
    out.reserve(static_cast<size_t>(length) * 3);
    for (jsize i = 0; i < length; ++i) {
        uint32_t code = units[i];
        if (code >= 0xD800 && code <= 0xDBFF && i + 1 < length && units[i + 1] >= 0xDC00 && units[i + 1] <= 0xDFFF) {
            code = 0x10000 + ((code - 0xD800) << 10) + (units[i + 1] - 0xDC00);
            ++i;
        } else if (code >= 0xD800 && code <= 0xDFFF) {
            code = 0xFFFD;
        }
        if (code < 0x80) {
            out += static_cast<char>(code);
        } else if (code < 0x800) {
            out += static_cast<char>(0xC0 | (code >> 6));
            out += static_cast<char>(0x80 | (code & 0x3F));
        } else if (code < 0x10000) {
            out += static_cast<char>(0xE0 | (code >> 12));
            out += static_cast<char>(0x80 | ((code >> 6) & 0x3F));
            out += static_cast<char>(0x80 | (code & 0x3F));
        } else {
            out += static_cast<char>(0xF0 | (code >> 18));
            out += static_cast<char>(0x80 | ((code >> 12) & 0x3F));
            out += static_cast<char>(0x80 | ((code >> 6) & 0x3F));
            out += static_cast<char>(0x80 | (code & 0x3F));
        }
    }
    return out;
}

// Copies a Java string array into UTF-8 strings. Returns false when the JVM has an exception pending.
bool readStrings(JNIEnv *env, jobjectArray array, std::vector<std::string> &out) {
    const jsize n = array ? env->GetArrayLength(array) : 0;
    for (jsize i = 0; i < n; ++i) {
        auto item = static_cast<jstring>(env->GetObjectArrayElement(array, i));
        if (!item) {
            out.emplace_back();
            continue;
        }
        out.push_back(toUtf8(env, item));
        env->DeleteLocalRef(item);
        if (env->ExceptionCheck()) return false;
    }
    return true;
}

bool readFloats(JNIEnv *env, jfloatArray samples, jint count, std::vector<float> &pcm) {
    if (!samples || count < 1 || count > env->GetArrayLength(samples)) return false;
    pcm.resize(count);
    env->GetFloatArrayRegion(samples, 0, count, pcm.data());
    return !env->ExceptionCheck();
}

}  // namespace

extern "C" JNIEXPORT jlong JNICALL
Java_com_thepatientzero_yank_speech_SpeechEngine_load(JNIEnv *env, jobject, jstring file, jint threads) {
    try {
        // Nothing transcribe.cpp logs reaches logcat: some of it names words it heard.
        static const bool quiet = [] { transcribe_log_set([](transcribe_log_level, const char *, void *) {}, nullptr); return true; }();
        (void) quiet;
        const char *path = env->GetStringUTFChars(file, nullptr);
        if (!path) { failure.store(TRANSCRIBE_ERR_OOM); return 0; }
        transcribe_model_load_params load;
        transcribe_model_load_params_init(&load);
        load.backend = TRANSCRIBE_BACKEND_CPU;
        transcribe_session_params options;
        transcribe_session_params_init(&options);
        options.n_threads = std::clamp<int>(threads, 1, kMaxThreads);
        transcribe_session *session = nullptr;
        transcribe_status status = TRANSCRIBE_ERR_OOM;
        try {
            status = transcribe_open(path, &load, &options, &session);
        } catch (const std::bad_alloc &) {
            env->ReleaseStringUTFChars(file, path);
            failure.store(TRANSCRIBE_ERR_OOM);
            return 0;
        } catch (...) {
            env->ReleaseStringUTFChars(file, path);
            failure.store(-1);
            return 0;
        }
        env->ReleaseStringUTFChars(file, path);
        failure.store(status);
        return status == TRANSCRIBE_OK ? reinterpret_cast<jlong>(session) : 0;
    } catch (const std::bad_alloc &) {
        failure.store(TRANSCRIBE_ERR_OOM);
        return 0;
    } catch (...) {
        failure.store(-1);
        return 0;
    }
}

extern "C" JNIEXPORT jboolean JNICALL
Java_com_thepatientzero_yank_speech_SpeechEngine_outOfMemory(JNIEnv *, jobject) { return failure.load() == TRANSCRIBE_ERR_OOM; }

extern "C" JNIEXPORT void JNICALL
Java_com_thepatientzero_yank_speech_SpeechEngine_free(JNIEnv *, jobject, jlong handle) {
    try { transcribe_close(reinterpret_cast<transcribe_session *>(handle)); } catch (...) {}
}

extern "C" JNIEXPORT void JNICALL
Java_com_thepatientzero_yank_speech_SpeechEngine_abort(JNIEnv *, jobject, jlong job) { abandon(job); }

// Returns UTF-8 bytes: the text on the first line, then one "start\tend\tword" line (milliseconds) per word. Null when
// the run failed or was abandoned. `soundsLike[i]` is a spelling that belongs to the term `soundsLikeTerm[i]`.
extern "C" JNIEXPORT jbyteArray JNICALL
Java_com_thepatientzero_yank_speech_SpeechEngine_decode(JNIEnv *env, jobject, jlong handle, jfloatArray samples, jint count,
                                                        jstring language, jobjectArray vocabulary,
                                                        jobjectArray soundsLike, jintArray soundsLikeTerm, jlong job) {
    try {
        auto session = reinterpret_cast<transcribe_session *>(handle);
        std::vector<float> pcm;
        if (!session || !readFloats(env, samples, count, pcm)) return nullptr;

        std::vector<std::string> terms;
        std::vector<std::string> spellings;
        if (!readStrings(env, vocabulary, terms) || !readStrings(env, soundsLike, spellings)) return nullptr;
        std::vector<int32_t> spellingTerm(spellings.size(), 0);
        if (soundsLikeTerm && static_cast<size_t>(env->GetArrayLength(soundsLikeTerm)) >= spellings.size() && !spellings.empty()) {
            env->GetIntArrayRegion(soundsLikeTerm, 0, static_cast<jsize>(spellings.size()), spellingTerm.data());
            if (env->ExceptionCheck()) return nullptr;
        }
        std::string languageHint;
        if (language) {
            languageHint = toUtf8(env, language);
            if (env->ExceptionCheck()) return nullptr;
        }

        std::vector<const char *> words;
        for (const auto &term : terms) words.push_back(term.c_str());
        std::vector<const char *> spelled;
        for (const auto &spelling : spellings) spelled.push_back(spelling.c_str());

        transcribe_parakeet_vocabulary_ext vocabularyExt;
        transcribe_parakeet_vocabulary_ext_init(&vocabularyExt);  // boost stays at -1, the family default
        vocabularyExt.sounds_like = spelled.empty() ? nullptr : spelled.data();
        vocabularyExt.sounds_like_term = spellingTerm.empty() ? nullptr : spellingTerm.data();
        vocabularyExt.n_sounds_like = static_cast<int32_t>(spelled.size());

        auto model = transcribe_get_model(session);
        transcribe_run_params params;
        transcribe_run_params_init(&params);
        // The custom words only go to a model that takes them.
        if (!words.empty() && transcribe_model_supports(model, TRANSCRIBE_FEATURE_VOCABULARY)) {
            params.vocabulary = words.data();
            params.n_vocabulary = static_cast<int32_t>(words.size());
            if (!spelled.empty() &&
                transcribe_model_accepts_ext_kind(model, TRANSCRIBE_EXT_SLOT_RUN, TRANSCRIBE_EXT_KIND_PARAKEET_VOCABULARY)) {
                params.family = &vocabularyExt.ext;
            }
        }
        if (!languageHint.empty()) params.language = languageHint.c_str();
        // The default asks for the finest timestamps the model can give: each word for Parakeet, each sentence for Whisper.

        struct AbortGuard {
            transcribe_session *s;
            ~AbortGuard() { transcribe_set_abort_callback(s, nullptr, nullptr); }
        } clearAbort{session};
        transcribe_set_abort_callback(session, [](void *mine) { return isAbandoned(*static_cast<const jlong *>(mine)); }, &job);

        if (transcribe_run(session, pcm.data(), count, &params) != TRANSCRIBE_OK) return nullptr;
        const char *text = transcribe_full_text(session);
        if (!text) return nullptr;
        std::string bytes(text);
        for (char &ch : bytes) if (ch == '\n') ch = ' ';
        const int nWords = transcribe_n_words(session);
        for (int i = 0; i < nWords; ++i) {
            transcribe_word word;
            transcribe_word_init(&word);
            if (transcribe_get_word(session, i, &word) != TRANSCRIBE_OK || !word.text) continue;
            bytes += '\n' + std::to_string(word.t0_ms) + '\t' + std::to_string(word.t1_ms) + '\t' + word.text;
        }
        if (nWords == 0) {
            // A model that gives no word times (Whisper) gives each sentence's times instead.
            const int nSegments = transcribe_n_segments(session);
            for (int i = 0; i < nSegments; ++i) {
                transcribe_segment segment;
                transcribe_segment_init(&segment);
                if (transcribe_get_segment(session, i, &segment) != TRANSCRIBE_OK || !segment.text) continue;
                std::string line(segment.text);
                for (char &ch : line) if (ch == '\n' || ch == '\t') ch = ' ';
                bytes += '\n' + std::to_string(segment.t0_ms) + '\t' + std::to_string(segment.t1_ms) + '\t' + line;
            }
        }
        // JNI's modified UTF-8 is not standard UTF-8, so the text goes out as bytes.
        auto result = env->NewByteArray(static_cast<jsize>(bytes.size()));
        if (result) env->SetByteArrayRegion(result, 0, static_cast<jsize>(bytes.size()), reinterpret_cast<const jbyte *>(bytes.data()));
        return result;
    } catch (...) {
        return nullptr;
    }
}

extern "C" JNIEXPORT jlong JNICALL
Java_com_thepatientzero_yank_speech_SpeechEngine_loadDiarizer(JNIEnv *env, jobject, jstring file, jint threads) {
    try {
        const char *path = env->GetStringUTFChars(file, nullptr);
        if (!path) { failure.store(TRANSCRIBE_ERR_OOM); return 0; }
        transcribe_model_load_params load;
        transcribe_model_load_params_init(&load);
        load.backend = TRANSCRIBE_BACKEND_CPU;
        auto *diarizer = new Diarizer();
        transcribe_status status = transcribe_model_load_file(path, &load, &diarizer->model);
        env->ReleaseStringUTFChars(file, path);
        if (status == TRANSCRIBE_OK) {
            transcribe_diarize_session_params options;
            transcribe_diarize_session_params_init(&options);
            options.n_threads = std::clamp<int>(threads, 1, kMaxThreads);
            status = transcribe_diarize_session_init(diarizer->model, &options, &diarizer->session);
        }
        failure.store(status);
        if (status != TRANSCRIBE_OK) {
            if (diarizer->model) transcribe_model_free(diarizer->model);
            delete diarizer;
            return 0;
        }
        return reinterpret_cast<jlong>(diarizer);
    } catch (...) {
        failure.store(-1);
        return 0;
    }
}

extern "C" JNIEXPORT void JNICALL
Java_com_thepatientzero_yank_speech_SpeechEngine_freeDiarizer(JNIEnv *, jobject, jlong handle) {
    try {
        auto *diarizer = reinterpret_cast<Diarizer *>(handle);
        if (!diarizer) return;
        if (diarizer->session) transcribe_diarize_session_free(diarizer->session);
        if (diarizer->model) transcribe_model_free(diarizer->model);
        delete diarizer;
    } catch (...) {}
}

// Returns who spoke when in a recording file as flat triples: start ms, end ms, speaker number (1-based). Null when the
// file cannot be read or the run failed or was abandoned.
extern "C" JNIEXPORT jlongArray JNICALL
Java_com_thepatientzero_yank_speech_SpeechEngine_diarizeFile(JNIEnv *env, jobject, jlong handle, jstring file, jlong job) {
    try {
        auto *diarizer = reinterpret_cast<Diarizer *>(handle);
        if (!diarizer || !diarizer->session || !file) return nullptr;
        const char *path = env->GetStringUTFChars(file, nullptr);
        if (!path) return nullptr;
        FILE *input = fopen(path, "rb");
        env->ReleaseStringUTFChars(file, path);
        if (!input) return nullptr;
        struct CloseFile {
            FILE *f;
            ~CloseFile() { fclose(f); }
        } closeInput{input};
        struct AbortGuard {
            transcribe_diarize_session *s;
            ~AbortGuard() {
                transcribe_diarize_set_abort_callback(s, nullptr, nullptr);
                transcribe_diarize_stream_reset(s);
            }
        } clearAbort{diarizer->session};
        transcribe_diarize_set_abort_callback(diarizer->session, [](void *mine) { return isAbandoned(*static_cast<const jlong *>(mine)); }, &job);
        transcribe_diarize_params params;
        transcribe_diarize_params_init(&params);
        if (transcribe_diarize_stream_begin(diarizer->session, &params) != TRANSCRIBE_OK) return nullptr;
        // The recording goes in a minute at a time, so a long meeting never has to fit in memory and the speakers keep their
        // numbers from start to end.
        std::vector<int16_t> raw(kDiarizeFeedSamples);
        std::vector<float> pcm(kDiarizeFeedSamples);
        size_t total = 0;
        size_t got;
        while ((got = fread(raw.data(), sizeof(int16_t), raw.size(), input)) > 0) {
            for (size_t i = 0; i < got; ++i) pcm[i] = raw[i] / 32768.0f;
            if (transcribe_diarize_stream_feed(diarizer->session, pcm.data(), static_cast<int>(got)) != TRANSCRIBE_OK) return nullptr;
            total += got;
        }
        if (ferror(input) || total == 0) return nullptr;
        if (transcribe_diarize_stream_flush(diarizer->session) != TRANSCRIBE_OK) return nullptr;
        const int n = transcribe_diarize_n_segments(diarizer->session);
        std::vector<jlong> flat;
        for (int i = 0; i < n; ++i) {
            transcribe_speaker_segment segment;
            transcribe_speaker_segment_init(&segment);
            if (transcribe_diarize_get_segment(diarizer->session, i, &segment) != TRANSCRIBE_OK || segment.speaker_id <= 0) continue;
            flat.push_back(segment.t0_ms);
            flat.push_back(segment.t1_ms);
            flat.push_back(segment.speaker_id);
        }
        auto result = env->NewLongArray(static_cast<jsize>(flat.size()));
        if (result) env->SetLongArrayRegion(result, 0, static_cast<jsize>(flat.size()), flat.data());
        return result;
    } catch (...) {
        return nullptr;
    }
}
