#include "GGUFBridge.h"
#if defined(__APPLE__)
#include <llama/llama.h>
#include <llama/mtmd.h>
#include <llama/mtmd-helper.h>
#else
#include "llama.h"
#include "mtmd.h"
#include "mtmd-helper.h"
#endif
#include <atomic>
#include <algorithm>
#include <cstdio>
#include <exception>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <string>

struct VWGGUFCancellation { std::atomic<bool> cancelled{false}; };
struct VWGGUF {
    VWGGUFOptions options{};
    llama_model * model = nullptr;
    llama_context * context = nullptr;
    mtmd_context * vision = nullptr;
    ~VWGGUF() {
        if (vision) mtmd_free(vision);
        if (context) llama_free(context);
        if (model) llama_model_free(model);
    }
};
static bool cancelled(void * value) {
    return value && static_cast<VWGGUFCancellation *>(value)->cancelled.load();
}
static bool progress(float, void * value) { return !cancelled(value); }
static void fail(char * error, size_t capacity, const char * message) {
    if (error && capacity) std::snprintf(error, capacity, "%s", message);
}
VWGGUFCancellation * vw_gguf_cancellation_create(void) { return new VWGGUFCancellation(); }
void vw_gguf_cancellation_cancel(VWGGUFCancellation * token) { if (token) token->cancelled = true; }
void vw_gguf_cancellation_free(VWGGUFCancellation * token) { delete token; }
void vw_gguf_free(VWGGUF * runtime) { delete runtime; }

VWGGUF * vw_gguf_open(const char * language, const char * projector, VWGGUFOptions options,
                     VWGGUFCancellation * token, char * error, size_t capacity) {
    try {
        static std::once_flag initialized;
        std::call_once(initialized, [] { llama_backend_init(); });
        if (!options.dimension || options.dimension > 8192 || options.context_tokens < 512 || options.context_tokens > 32768 ||
            options.batch_tokens < 32 || options.batch_tokens > 2048 || options.batch_tokens > options.context_tokens || !options.threads || options.threads > 8 ||
            !options.patch_multiple || options.patch_multiple > 64 || !options.maximum_image_tokens || options.maximum_image_tokens > 8192 ||
            !options.minimum_image_tokens || options.minimum_image_tokens > options.maximum_image_tokens ||
            options.maximum_image_tokens + 128 > options.context_tokens ||
            options.pooling < 0 || options.pooling > 2) throw std::runtime_error("Invalid GGUF runtime options.");
        auto runtime = std::make_unique<VWGGUF>();
        runtime->options = options;
        auto mp = llama_model_default_params();
        mp.n_gpu_layers = options.metal ? 99 : 0;
        mp.load_mode = LLAMA_LOAD_MODE_MMAP;
        mp.progress_callback = progress;
        mp.progress_callback_user_data = token;
        runtime->model = llama_model_load_from_file(language, mp);
        if (!runtime->model) throw std::runtime_error("Falha ao carregar language GGUF.");
        if (llama_model_n_embd_out(runtime->model) != static_cast<int32_t>(options.dimension)) throw std::runtime_error("Embedding dimension does not match profile.");
        auto cp = llama_context_default_params();
        cp.n_ctx = options.context_tokens;
        cp.n_batch = options.batch_tokens;
        cp.n_ubatch = options.batch_tokens;
        cp.n_seq_max = 1;
        cp.n_threads = options.threads;
        cp.n_threads_batch = options.threads;
        cp.embeddings = true;
        cp.pooling_type = options.pooling == 0 ? LLAMA_POOLING_TYPE_LAST : (options.pooling == 1 ? LLAMA_POOLING_TYPE_MEAN : LLAMA_POOLING_TYPE_CLS);
        cp.offload_kqv = options.metal;
        cp.op_offload = options.metal;
        cp.abort_callback = cancelled;
        cp.abort_callback_data = token;
        runtime->context = llama_init_from_model(runtime->model, cp);
        if (!runtime->context) throw std::runtime_error("Falha ao criar contexto GGUF.");
        auto vp = mtmd_context_params_default();
        vp.use_gpu = options.metal;
        vp.n_threads = options.threads;
        vp.image_min_tokens = options.minimum_image_tokens;
        vp.image_max_tokens = options.maximum_image_tokens;
        vp.warmup = false;
        vp.progress_callback = progress;
        vp.progress_callback_user_data = token;
        runtime->vision = mtmd_init_from_file(projector, runtime->model, vp);
        if (!runtime->vision || !mtmd_support_vision(runtime->vision)) throw std::runtime_error("Projetor GGUF indisponível.");
        llama_set_abort_callback(runtime->context, nullptr, nullptr);
        if (cancelled(token)) throw std::runtime_error("GGUF cancelado.");
        return runtime.release();
    } catch (const std::exception & ex) { fail(error, capacity, ex.what()); return nullptr; }
}

int vw_gguf_image(VWGGUF * runtime, const uint8_t * rgb, uint32_t width, uint32_t height,
                  const char * prompt_template, float * output, size_t count, VWGGUFCancellation * token, char * error, size_t capacity) {
    if (!runtime || !rgb || !output || !prompt_template || count != runtime->options.dimension || !width || !height ||
        width % runtime->options.patch_multiple || height % runtime->options.patch_multiple ||
        uint64_t(width) * height > uint64_t(runtime->options.maximum_image_tokens) * runtime->options.patch_multiple * runtime->options.patch_multiple) {
        fail(error, capacity, "Entrada GGUF inválida."); return 1;
    }
    // Reset callbacks and all recurrent/KV state on every exit, including errors.
    struct Cleanup {
        llama_context * ctx;
        ~Cleanup() {
            llama_set_abort_callback(ctx, nullptr, nullptr);
            llama_memory_clear(llama_get_memory(ctx), true);
        }
    } cleanup{runtime->context};
    try {
        if (cancelled(token)) return 2;
        llama_memory_clear(llama_get_memory(runtime->context), true);
        llama_set_abort_callback(runtime->context, cancelled, token);
        std::unique_ptr<mtmd_bitmap, decltype(&mtmd_bitmap_free)> bitmap(mtmd_bitmap_init(width, height, rgb), mtmd_bitmap_free);
        std::unique_ptr<mtmd_input_chunks, decltype(&mtmd_input_chunks_free)> chunks(mtmd_input_chunks_init(), mtmd_input_chunks_free);
        if (!bitmap || !chunks) throw std::runtime_error("Falha ao preparar imagem GGUF.");
        // mtmd adds vision delimiters; add_special appends the GGUF <embedding> EOS once.
        std::string prompt(prompt_template);
        auto marker = prompt.find("{media}");
        if (marker == std::string::npos || prompt.find("{media}", marker + 7) != std::string::npos) throw std::runtime_error("Invalid media prompt template.");
        prompt.replace(marker, 7, mtmd_get_marker(runtime->vision));
        mtmd_input_text text{prompt.data(), prompt.size(), runtime->options.add_special, runtime->options.parse_special};
        const mtmd_bitmap * inputs[] = {bitmap.get()};
        if (mtmd_tokenize(runtime->vision, chunks.get(), &text, inputs, 1)) throw std::runtime_error("Falha ao tokenizar GGUF.");
        if (mtmd_helper_get_n_tokens(chunks.get()) > runtime->options.context_tokens) throw std::runtime_error("Contexto GGUF excedido.");
        llama_pos past = 0;
        for (size_t i = 0; i < mtmd_input_chunks_size(chunks.get()); ++i) {
            if (cancelled(token)) return 2;
            const auto * chunk = mtmd_input_chunks_get(chunks.get(), i);
            const bool last = i + 1 == mtmd_input_chunks_size(chunks.get());
            int status = mtmd_helper_eval_chunk_single(runtime->vision, runtime->context, chunk, past, 0, runtime->options.batch_tokens, last, &past);
            if (status) {
                if (cancelled(token)) return 2;
                throw std::runtime_error("Falha na inferência GGUF.");
            }
        }
        if (cancelled(token)) return 2;
        const float * embedding = llama_get_embeddings_seq(runtime->context, 0);
        if (!embedding) throw std::runtime_error("GGUF não retornou embedding.");
        std::copy(embedding, embedding + count, output);
        return 0;
    } catch (const std::exception & ex) { fail(error, capacity, ex.what()); return 1; }
}
