# llama.cpp for AMD GPUs, the targets upstream's list leaves out

The workflow `.github/workflows/llama-rocm.yml` builds [llama.cpp](https://github.com/ggml-org/llama.cpp) b13543, commit
`78a515242438a27c7ae230e1a631be93cbc0fb59`, with the options of upstream's own release job `ubuntu-24-rocm`, for the
GPU targets of that job that upstream's HIP release list does not hold. llama.cpp is MIT licensed and is built
unchanged.

- `pins.env` and `sdk.txt` pin the source and AMD's ROCm packages. Both are checked before use.
- `build.sh` is the build. Its compile step has no network.
- A tag `llama-b13543-rocm-rest-*` publishes the archive with its `SHA256SUMS`. A push to the branch `llama-rocm`
  builds and publishes nothing.

The archive carries no ROCm library. It needs ROCm 10's HIP runtime, hipBLAS and rocBLAS. A release says which targets
it holds.
