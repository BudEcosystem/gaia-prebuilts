# Gaia prebuilts

Ready-built archives of the components Gaia installs, so that a machine can fetch a component in minutes instead of
compiling it from source.

- **Archives, and the recipes that build some of them.** This repository holds no source code of Gaia itself. Each
  archive is published as an asset of a release named after its component and version, together with its SHA-256
  checksum and a licence manifest. Where an archive is built here, the workflow and scripts that build it sit beside it,
  so anyone can rebuild it and compare.
- **`llama-rocm/`** and its workflow build llama.cpp b13543 (upstream commit
  `78a515242438a27c7ae230e1a631be93cbc0fb59`, MIT) for the AMD GPU targets upstream's HIP release list leaves out.
- **Gaia checks every file.** A Gaia recipe pins each archive by its SHA-256 digest and refuses any file that does not
  match. If an archive is missing or fails its proof, Gaia builds the component from source instead.
- **Third-party licences.** Archives that contain third-party software carry that software's licence texts. Where a
  licence requires it (GPL components, for example), the release also links the exact corresponding source.

Gaia is made by Bud Ecosystem.
