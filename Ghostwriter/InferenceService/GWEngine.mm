#import "GWEngine.h"
#import <Metal/Metal.h>
#include "llama.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cctype>
#include <cstring>
#include <string>
#include <vector>

namespace {

static void gw_silent_log_callback(enum ggml_log_level level, const char * text, void * user_data) {
    (void)level;
    (void)text;
    (void)user_data;
    // Intentionally suppress llama.cpp logs so user text and internal prompts never appear in console logs.
}

static bool is_utf8_complete(const std::string &buf) {
    size_t i = 0;
    const size_t n = buf.size();
    while (i < n) {
        unsigned char c = static_cast<unsigned char>(buf[i]);
        size_t len = 0;
        if ((c & 0x80) == 0x00) len = 1;
        else if ((c & 0xE0) == 0xC0) len = 2;
        else if ((c & 0xF0) == 0xE0) len = 3;
        else if ((c & 0xF8) == 0xF0) len = 4;
        else return false;
        if (i + len > n) return false;
        for (size_t k = 1; k < len; ++k) {
            if ((static_cast<unsigned char>(buf[i + k]) & 0xC0) != 0x80) {
                return false;
            }
        }
        i += len;
    }
    return true;
}

static size_t utf8_valid_prefix_len(const std::string &buf) {
    size_t i = 0;
    const size_t n = buf.size();
    while (i < n) {
        unsigned char c = static_cast<unsigned char>(buf[i]);
        size_t len = 0;
        if ((c & 0x80) == 0x00) len = 1;
        else if ((c & 0xE0) == 0xC0) len = 2;
        else if ((c & 0xF0) == 0xE0) len = 3;
        else if ((c & 0xF8) == 0xF0) len = 4;
        else break;
        if (i + len > n) break;
        bool ok = true;
        for (size_t k = 1; k < len; ++k) {
            if ((static_cast<unsigned char>(buf[i + k]) & 0xC0) != 0x80) {
                ok = false;
                break;
            }
        }
        if (!ok) break;
        i += len;
    }
    return i;
}

static bool is_ascii_word_byte(unsigned char c) {
    return std::isalnum(c) != 0 || c == '\'' || c == '-';
}

static bool is_boundary_char(unsigned char c) {
    return c == ' ' || c == ',' || c == '.' || c == '!' || c == '?' || c == ';' || c == ':' || c == '\n' || c == '\r' || c == '\t';
}

static int count_complete_words(const std::string &s) {
    int count = 0;
    bool inWord = false;
    for (unsigned char c : s) {
        bool wordish = (c >= 0x80) || std::isalnum(c);
        if (wordish) {
            if (!inWord) {
                count++;
                inWord = true;
            }
        } else if (c == '\'' || c == '-') {
            // Keep inside current word if already in one.
        } else {
            inWord = false;
        }
    }
    return count;
}

static double token_softmax_probability(const float *logits, int32_t n_vocab, llama_token chosen) {
    if (!logits || n_vocab <= 0 || chosen < 0 || chosen >= n_vocab) {
        return 0.0;
    }
    float max_logit = logits[0];
    for (int32_t i = 1; i < n_vocab; ++i) {
        if (logits[i] > max_logit) {
            max_logit = logits[i];
        }
    }
    const float cutoff = max_logit - 16.0f;
    if (logits[chosen] < cutoff) {
        return 0.0;
    }
    double sum_exp = 0.0;
    for (int32_t i = 0; i < n_vocab; ++i) {
        float l = logits[i];
        if (l >= cutoff) {
            sum_exp += std::exp(static_cast<double>(l - max_logit));
        }
    }
    if (sum_exp <= 0.0) return 0.0;
    return std::exp(static_cast<double>(logits[chosen] - max_logit)) / sum_exp;
}

static std::string token_piece_string(const struct llama_vocab *vocab, llama_token token) {
    char buf[256];
    int32_t n = llama_token_to_piece(vocab, token, buf, sizeof(buf), 0, false);
    if (n < 0) {
        std::string large(static_cast<size_t>(-n), '\0');
        int32_t n2 = llama_token_to_piece(vocab, token, large.data(), static_cast<int32_t>(large.size()), 0, false);
        if (n2 > 0) {
            large.resize(static_cast<size_t>(n2));
            return large;
        }
        return {};
    }
    if (n == 0) return {};
    return std::string(buf, static_cast<size_t>(n));
}

/// Marks code and markup. Prose suggestions never need them unless the draft already does.
static const char kCodeCharacters[] = "<>{}[]`|\\=_^~$#*@";

static const uint32_t kDigits = 1u << 31;

static uint32_t code_mask(const std::string &text) {
    uint32_t mask = 0;
    for (char c : text) {
        const char *hit = c ? std::strchr(kCodeCharacters, c) : nullptr;
        if (hit) mask |= 1u << (hit - kCodeCharacters);
        else if (c >= '0' && c <= '9') mask |= kDigits;
    }
    return mask;
}

} // namespace

@implementation GWEngine {
    struct llama_model *_model;
    struct llama_context *_ctx;
    std::vector<uint32_t> _codeMasks;
    std::vector<std::string> _pieces;
    std::vector<llama_token> _cachedTokens;
    std::vector<llama_token> _backgroundTokens;
    NSString *_background;
    std::atomic<int64_t> _cancelledID;
    std::atomic<int64_t> _activeRequestID;
    NSString *_loadedModelPath;
}

+ (void)initializeBackendOnce {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        llama_log_set(gw_silent_log_callback, nullptr);
        llama_backend_init();
    });
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _model = nullptr;
        _ctx = nullptr;
        _cancelledID.store(0);
        _activeRequestID.store(0);
        [GWEngine initializeBackendOnce];
    }
    return self;
}

- (void)dealloc {
    [self unloadModel];
}

- (BOOL)isLoaded {
    return _model != nullptr && _ctx != nullptr;
}

- (NSString *)background {
    return _background ?: @"";
}

- (void)setBackground:(NSString *)background {
    if ([self.background isEqualToString:background]) return;
    _background = [background copy];
    [self prepareBackground];
}

/// Leaves room for 512 tokens of draft and the suggestion.
- (void)prepareBackground {
    _backgroundTokens.clear();
    if (!_model || self.background.length == 0) return;
    std::string text(self.background.UTF8String ?: "");
    _backgroundTokens = [self tokenizeText:text vocab:llama_model_get_vocab(_model) special:true];
    if (_backgroundTokens.size() > 1450) _backgroundTokens.clear();
}

- (NSString *)loadedModelPath {
    return _loadedModelPath;
}

- (BOOL)loadModelAtPath:(NSString *)path error:(NSError **)error {
    if (self.isLoaded && [_loadedModelPath isEqualToString:path]) {
        return YES;
    }

    [self unloadModel];

    if (path.length == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"Ghostwriter.GWEngine" code:GWEngineResultInvalid userInfo:@{NSLocalizedDescriptionKey: @"Empty model path"}];
        }
        return NO;
    }

    struct llama_model_params mparams = llama_model_default_params();
    // Some launch contexts advertise a Metal backend without a usable device.
    static ggml_backend_dev_t cpuOnly[] = { nullptr };
    const bool useGPU = [MTLCreateSystemDefaultDevice() newCommandQueue] != nil;
    if (!useGPU) mparams.devices = cpuOnly;
    mparams.n_gpu_layers = useGPU ? 99 : 0;

    _model = llama_model_load_from_file(path.fileSystemRepresentation, mparams);
    if (!_model) {
        if (error) {
            *error = [NSError errorWithDomain:@"Ghostwriter.GWEngine" code:GWEngineResultRuntimeFailure userInfo:@{NSLocalizedDescriptionKey: @"Failed to load GGUF model"}];
        }
        return NO;
    }

    struct llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx = 2048;
    cparams.n_batch = 512;
    cparams.n_seq_max = 1;
    if (!useGPU) {
        cparams.offload_kqv = false;
        cparams.op_offload = false;
        cparams.n_threads = 4;
        cparams.n_threads_batch = 4;
    }

    _ctx = llama_init_from_model(_model, cparams);
    if (!_ctx) {
        [self unloadModel];
        if (error) {
            *error = [NSError errorWithDomain:@"Ghostwriter.GWEngine" code:GWEngineResultRuntimeFailure userInfo:@{NSLocalizedDescriptionKey: @"Failed to initialize llama context"}];
        }
        return NO;
    }

    _loadedModelPath = [path copy];
    _cachedTokens.clear();
    [self prepareBackground];

    // Warm the Metal pipeline with a short synthetic prompt, then clear KV cache.
    const struct llama_vocab *vocab = llama_model_get_vocab(_model);
    if (vocab) {
        const int32_t count = llama_vocab_n_tokens(vocab);
        _codeMasks.resize(static_cast<size_t>(count));
        _pieces.resize(static_cast<size_t>(count));
        for (int32_t tok = 0; tok < count; ++tok) {
            _pieces[tok] = token_piece_string(vocab, tok);
            _codeMasks[tok] = code_mask(_pieces[tok]);
        }
        const char *warmPrompt = "Hello";
        std::vector<llama_token> warmTokens(16);
        int32_t nWarm = llama_tokenize(vocab, warmPrompt, 5, warmTokens.data(), static_cast<int32_t>(warmTokens.size()), true, false);
        if (nWarm > 0) {
            warmTokens.resize(static_cast<size_t>(nWarm));
            struct llama_batch batch = llama_batch_get_one(warmTokens.data(), nWarm);
            (void)llama_decode(_ctx, batch);
            llama_memory_clear(llama_get_memory(_ctx), true);
        }
    }

    return YES;
}

- (void)cancelRequestID:(int64_t)requestID {
    _cancelledID.store(requestID, std::memory_order_release);
}

- (BOOL)isRequestCancelled:(int64_t)requestID {
    int64_t cancelled = _cancelledID.load(std::memory_order_acquire);
    return cancelled == requestID || cancelled == -1;
}

- (void)resetContext {
    _cancelledID.store(-1, std::memory_order_release);
    size_t keep = 0;
    const size_t limit = std::min(_cachedTokens.size(), _backgroundTokens.size());
    while (keep < limit && _cachedTokens[keep] == _backgroundTokens[keep]) ++keep;
    if (_ctx && keep > 0 && llama_memory_seq_rm(llama_get_memory(_ctx), 0, static_cast<llama_pos>(keep), -1)) {
        _cachedTokens.resize(keep);
        return;
    }
    if (_ctx) {
        llama_memory_clear(llama_get_memory(_ctx), true);
    }
    _cachedTokens.clear();
}

- (void)unloadModel {
    if (_ctx) {
        llama_free(_ctx);
        _ctx = nullptr;
    }
    if (_model) {
        llama_model_free(_model);
        _model = nullptr;
    }
    _cachedTokens.clear();
    _loadedModelPath = nil;
}

- (std::vector<llama_token>)tokenizeText:(const std::string &)utf8 vocab:(const struct llama_vocab *)vocab special:(bool)special {
    if (utf8.empty()) return {};
    int32_t maxTokens = static_cast<int32_t>(utf8.size()) + 16;
    std::vector<llama_token> tokens(static_cast<size_t>(maxTokens));
    int32_t n = llama_tokenize(vocab, utf8.data(), static_cast<int32_t>(utf8.size()), tokens.data(), maxTokens, special, false);
    if (n < 0) {
        tokens.resize(static_cast<size_t>(-n));
        n = llama_tokenize(vocab, utf8.data(), static_cast<int32_t>(utf8.size()), tokens.data(), static_cast<int32_t>(tokens.size()), special, false);
    }
    if (n <= 0) return {};
    tokens.resize(static_cast<size_t>(n));
    return tokens;
}

- (BOOL)evaluatePromptTokens:(const std::vector<llama_token> &)promptTokens {
    if (!_ctx || promptTokens.empty()) return NO;

    llama_memory_t mem = llama_get_memory(_ctx);

    // Find longest common prefix with cached tokens.
    size_t lcp = 0;
    const size_t minSize = std::min(_cachedTokens.size(), promptTokens.size());
    while (lcp < minSize && _cachedTokens[lcp] == promptTokens[lcp]) {
        ++lcp;
    }

    // Always re-evaluate at least the last prompt token so logits are fresh.
    size_t keep = std::min(lcp, promptTokens.size() > 0 ? promptTokens.size() - 1 : 0);

    if (keep == 0) {
        llama_memory_clear(mem, true);
        _cachedTokens.clear();
    } else if (keep < _cachedTokens.size()) {
        if (!llama_memory_seq_rm(mem, 0, static_cast<llama_pos>(keep), -1)) {
            llama_memory_clear(mem, true);
            _cachedTokens.clear();
            keep = 0;
        } else {
            _cachedTokens.resize(keep);
        }
    }

    // Feed remaining prompt tokens in chunks up to n_batch (512).
    const size_t batchLimit = 512;
    size_t offset = keep;
    while (offset < promptTokens.size()) {
        size_t chunk = std::min(batchLimit, promptTokens.size() - offset);
        std::vector<llama_token> slice(promptTokens.begin() + static_cast<ptrdiff_t>(offset),
                                       promptTokens.begin() + static_cast<ptrdiff_t>(offset + chunk));
        struct llama_batch batch = llama_batch_get_one(slice.data(), static_cast<int32_t>(slice.size()));
        if (llama_decode(_ctx, batch) != 0) {
            llama_memory_clear(mem, true);
            _cachedTokens.clear();
            return NO;
        }
        offset += chunk;
    }

    _cachedTokens = promptTokens;
    return YES;
}

- (GWEngineResult)generateForPrefix:(NSString *)prefix
                          requestID:(int64_t)requestID
                          maxTokens:(NSInteger)maxTokens
                           maxWords:(NSInteger)maxWords
                          timeoutMs:(NSInteger)timeoutMs
                            onFrame:(GWEngineFrameBlock)onFrame {
    if (!self.isLoaded) {
        return GWEngineResultUnavailable;
    }
    if (!prefix || prefix.length == 0 || maxTokens <= 0 || maxWords <= 0) {
        return GWEngineResultInvalid;
    }

    // Reset wildcard cancellation (-1) if a fresh request starts after reset.
    int64_t expectedWildcard = -1;
    _cancelledID.compare_exchange_strong(expectedWildcard, 0, std::memory_order_acq_rel);
    _activeRequestID.store(requestID, std::memory_order_release);

    if ([self isRequestCancelled:requestID]) {
        return GWEngineResultCancelled;
    }

    const auto startTime = std::chrono::steady_clock::now();
    const auto budget = std::chrono::milliseconds(timeoutMs > 0 ? timeoutMs : 500);
    auto deadline = startTime + budget;

    const struct llama_vocab *vocab = llama_model_get_vocab(_model);
    if (!vocab) {
        return GWEngineResultRuntimeFailure;
    }
    const int32_t nVocab = llama_vocab_n_tokens(vocab);

    std::string utf8Prompt = prefix.UTF8String ? std::string(prefix.UTF8String) : std::string();
    if (utf8Prompt.empty()) {
        return GWEngineResultInvalid;
    }

    // Check if prompt ends with an unfinished ASCII word (for clean boundary regeneration).
    std::string stablePrefix = utf8Prompt;
    std::string partialWord;
    if (!utf8Prompt.empty() && is_ascii_word_byte(static_cast<unsigned char>(utf8Prompt.back()))) {
        size_t pos = utf8Prompt.size();
        while (pos > 0 && is_ascii_word_byte(static_cast<unsigned char>(utf8Prompt[pos - 1]))) {
            --pos;
        }
        if (pos > 0 && (utf8Prompt.size() - pos) <= 16) {
            stablePrefix = utf8Prompt.substr(0, pos);
            partialWord = utf8Prompt.substr(pos);
        }
    }

    // Tokens carry the space in front of a word. A prompt ending in a bare space is something
    // the model rarely saw, and it answers with markup or digits. Hand the space back instead.
    size_t spaces = 0;
    while (spaces < stablePrefix.size() && stablePrefix[stablePrefix.size() - 1 - spaces] == ' ') ++spaces;
    if (spaces > 0 && spaces < stablePrefix.size() && stablePrefix[stablePrefix.size() - 1 - spaces] != '\n') {
        stablePrefix.resize(stablePrefix.size() - spaces);
        partialWord.insert(0, " ");
    }

    // Tokenize prompt; enforce 512-token cap by trimming at a word boundary and re-tokenizing.
    auto tokenizeCapped = [&](std::string text) -> std::vector<llama_token> {
        const bool alone = _backgroundTokens.empty();
        auto toks = [self tokenizeText:text vocab:vocab special:alone];
        while (toks.size() > 512 && text.size() > 32) {
            size_t cut = text.size() / 4;
            size_t sp = text.find(' ', cut);
            if (sp != std::string::npos && sp + 1 < text.size()) {
                text = text.substr(sp + 1);
            } else {
                while (cut < text.size() && (text[cut] & 0xc0) == 0x80) ++cut;
                text = text.substr(cut);
            }
            toks = [self tokenizeText:text vocab:vocab special:alone];
        }
        if (!toks.empty()) toks.insert(toks.begin(), _backgroundTokens.begin(), _backgroundTokens.end());
        return toks;
    };

    // Strategy: when partialWord is non-empty, try regenerating from stablePrefix with
    // exact prefix-constrained matching for the first token(s); if that fails to match
    // partialWord within greedy search, fall back to direct tokenization of utf8Prompt.
    bool useBoundaryRegen = !partialWord.empty();
    std::vector<llama_token> promptTokens = tokenizeCapped(useBoundaryRegen ? stablePrefix : utf8Prompt);
    if (promptTokens.empty()) {
        return GWEngineResultInvalid;
    }

    // Reading new background text is a one-off cost. It must not use up the time for writing.
    const bool coldBackground = _cachedTokens.size() < _backgroundTokens.size() ||
        !std::equal(_backgroundTokens.begin(), _backgroundTokens.end(), _cachedTokens.begin());
    if (![self evaluatePromptTokens:promptTokens]) {
        return GWEngineResultRuntimeFailure;
    }
    if (coldBackground) deadline = std::chrono::steady_clock::now() + budget;

    const uint32_t blocked = ~code_mask(utf8Prompt);
    std::string pendingPartial = useBoundaryRegen ? partialWord : std::string();
    std::string rawGenerated;
    std::string publishedText;
    bool naturalStop = false;
    NSInteger sequence = 0;

    // First-word confidence tracking: geometric mean of softmax probabilities of selected tokens
    // belonging to the first lexical word (excluding a trailing boundary token).
    double firstWordLogProbSum = 0.0;
    int firstWordTokenCount = 0;
    bool firstWordFinished = false;
    bool firstWordStarted = false;

    const NSInteger cappedMaxTokens = std::min<NSInteger>(maxTokens, 24);
    const NSInteger cappedMaxWords = std::min<NSInteger>(maxWords, 7);

    for (NSInteger step = 0; step < cappedMaxTokens + (useBoundaryRegen ? 4 : 0); ++step) {
        if ([self isRequestCancelled:requestID]) {
            return GWEngineResultCancelled;
        }
        if (std::chrono::steady_clock::now() >= deadline) {
            break;
        }

        const float *logits = llama_get_logits_ith(_ctx, -1);
        if (!logits) {
            return GWEngineResultRuntimeFailure;
        }

        llama_token nextToken = -1;
        std::string piece;

        if (!pendingPartial.empty()) {
            // The likeliest token that fits what was typed, however unlikely the word was.
            // Giving up early would leave the model with a word cut in a place it never saw.
            llama_token bestTok = -1;
            for (int32_t tok = 0; tok < nVocab; ++tok) {
                if (bestTok >= 0 && logits[tok] <= logits[bestTok]) continue;
                const std::string &p = _pieces[tok];
                if (p.empty() || p.compare(0, std::min(p.size(), pendingPartial.size()), pendingPartial, 0,
                                           std::min(p.size(), pendingPartial.size())) != 0) continue;
                if (llama_vocab_is_eog(vocab, tok) || (_codeMasks[tok] & blocked & ~kDigits)) continue;
                if (p.find_first_not_of(' ') == std::string::npos) continue;
                bestTok = tok;
            }
            const std::string bestPiece = bestTok >= 0 ? _pieces[bestTok] : std::string();

            if (bestTok >= 0) {
                nextToken = bestTok;
                if (bestPiece.size() <= pendingPartial.size()) {
                    pendingPartial.erase(0, bestPiece.size());
                    piece.clear(); // Still consuming typed partial prefix.
                } else {
                    piece = bestPiece.substr(pendingPartial.size());
                    pendingPartial.clear();
                }
            } else {
                // Fallback: switch to direct utf8Prompt once if constrained boundary match wasn't found.
                useBoundaryRegen = false;
                pendingPartial.clear();
                rawGenerated.clear();
                promptTokens = tokenizeCapped(utf8Prompt);
                if (promptTokens.empty() || ![self evaluatePromptTokens:promptTokens]) {
                    return GWEngineResultRuntimeFailure;
                }
                continue;
            }
        } else {
            // Where the model wanted markup, a number is only the next best placeholder.
            llama_token best = 0, plain = -1, worded = -1;
            for (int32_t tok = 0; tok < nVocab; ++tok) {
                if (logits[tok] > logits[best]) best = tok;
                const uint32_t mask = _codeMasks[tok];
                if (mask & blocked & ~kDigits) continue;
                if (plain < 0 || logits[tok] > logits[plain]) plain = tok;
                if (!(mask & kDigits) && (worded < 0 || logits[tok] > logits[worded])) worded = tok;
            }
            nextToken = best == plain ? best : worded;
            if (llama_vocab_is_eog(vocab, nextToken)) {
                naturalStop = true;
                break;
            }
            piece = token_piece_string(vocab, nextToken);
        }

        // Compute probability for first-word confidence scoring before advancing decode.
        if (!piece.empty() && !firstWordFinished) {
            double prob = token_softmax_probability(logits, nVocab, nextToken);
            bool hasWordChar = false;
            bool endsWithBoundary = false;
            for (unsigned char c : piece) {
                if ((c >= 0x80) || std::isalnum(c)) hasWordChar = true;
            }
            if (!piece.empty() && is_boundary_char(static_cast<unsigned char>(piece.back()))) {
                endsWithBoundary = true;
            }
            bool startsWithBoundary = !piece.empty() && is_boundary_char(static_cast<unsigned char>(piece.front()));

            if (firstWordStarted && startsWithBoundary) {
                // Trailing boundary token — exclude from first-word geometric mean.
                firstWordFinished = true;
            } else {
                if (hasWordChar) {
                    firstWordStarted = true;
                    firstWordLogProbSum += std::log(std::max(prob, 1e-12));
                    firstWordTokenCount += 1;
                }
                if (firstWordStarted && endsWithBoundary) {
                    firstWordFinished = true;
                }
            }
        }

        // Append piece and check stopping conditions.
        if (!piece.empty()) {
            size_t nlPos = piece.find_first_of("\n\r");
            if (nlPos != std::string::npos) {
                naturalStop = true;
                rawGenerated.append(piece.substr(0, nlPos));
                break;
            }
            rawGenerated.append(piece);
        }

        // A token like " tomorrow" completes the PREVIOUS word. Emit before
        // evaluating another token, even if the new word itself is incomplete.
        if (pendingPartial.empty() && !rawGenerated.empty()) {
            size_t boundary = rawGenerated.find_last_of(" \t,.;:!?");
            if (boundary != std::string::npos) {
                std::string stable = rawGenerated.substr(0, boundary + 1);
                while (!stable.empty() && std::isspace((unsigned char)stable.back())) stable.pop_back();
                int words = count_complete_words(stable);
                if (words > 0 && stable != publishedText && is_utf8_complete(stable)) {
                    double conf = firstWordTokenCount > 0 ? std::exp(firstWordLogProbSum / firstWordTokenCount) : 1;
                    NSString *suffix = [[NSString alloc] initWithBytes:stable.data()
                                                              length:stable.size() encoding:NSUTF8StringEncoding];
                    if (suffix && onFrame && ![self isRequestCancelled:requestID]) {
                        publishedText = stable;
                        onFrame(++sequence, suffix, conf, NO);
                    }
                }
                if (words >= cappedMaxWords || (words > 0 && !stable.empty() &&
                    std::string(".!?").find(stable.back()) != std::string::npos)) break;
            }
        }
        if ([self isRequestCancelled:requestID]) return GWEngineResultCancelled;
        llama_token tokCopy = nextToken;
        struct llama_batch nextBatch = llama_batch_get_one(&tokCopy, 1);
        if (llama_decode(_ctx, nextBatch) != 0) {
            [self resetContext];
            return GWEngineResultRuntimeFailure;
        }
        _cachedTokens.push_back(nextToken);
    }

    if ([self isRequestCancelled:requestID]) return GWEngineResultCancelled;
    // Truncation (deadline or budget) must never turn a fragment into a word.
    if (!naturalStop) rawGenerated = publishedText;

    // Final valid UTF-8 flush.
    size_t validLen = utf8_valid_prefix_len(rawGenerated);
    if (validLen > 0) {
        std::string finalStr = rawGenerated.substr(0, validLen);
        while (!finalStr.empty() && finalStr.back() == ' ') {
            finalStr.pop_back();
        }
        if (!finalStr.empty()) {
            double conf = firstWordTokenCount > 0 ? std::exp(firstWordLogProbSum / static_cast<double>(firstWordTokenCount)) : 1.0;
            NSString *nsSuffix = [[NSString alloc] initWithBytes:finalStr.data()
                                                          length:finalStr.size()
                                                        encoding:NSUTF8StringEncoding];
            if (nsSuffix && onFrame) {
                sequence += 1;
                onFrame(sequence, nsSuffix, conf, YES);
            }
        }
    }

    return GWEngineResultDone;
}

@end
