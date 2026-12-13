---
max_tokens: 250
expect: (memory|RAM|VRAM)
---
Summarize the text below in exactly three bullet points.

Running large language models locally is limited mostly by memory. The weights must fit in GPU memory (VRAM) to be fast; layers that do not fit are run on the CPU from system RAM, which is several times slower. Quantization shrinks the weights: a 4-bit model needs roughly a quarter of the memory of a 16-bit one, at a small cost in quality. The context window also costs memory, because the key/value cache grows with every token; quantizing the cache to 8 bits halves that cost. Mixture-of-experts models activate only a few experts per token, so engines can keep the experts in RAM and still generate quickly. Measuring tokens per second separately for prompt processing and for generation shows where the time goes: prompt processing is compute-bound, generation is memory-bandwidth-bound.
