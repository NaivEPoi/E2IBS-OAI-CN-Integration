# E2IBS Core-PKG ↔ Base Station integration — change log

This document lists every file changed to implement the full **E2IBS** scheme
(Fig. 4) across the OAI 5G core and RAN, plus the two follow-ups:

1. FourQ builds with **gcc, `-O1`, AVX2** (the upstream `make ARCH=x64` config).
2. A **self-contained mode** (`--e2ibs-selfcontained`) that restores the original
   demo where the gNB is its own PKG (no Core-PKG / NGAP key request).

Two repositories are involved:

- **`E2IBS-OAI-CN-Integration/`** — the 5G core (renamed from `OAI-CN-EXT-AUTH`),
  containing the **CPKG** (renamed from `dsnf`) and the modified **AMF**.
- **`E2IBS-OAI-Integration/`** — the RAN (gNB + UE) submodule.

**Runtime modes**
- *Networked (default):* gNB → NGAP `NGSigningRequest(NRCell_ID)` → AMF → REST
  `POST /keyext` → CPKG extracts `(sk_BS, PK_BS, U_BS)` → NGAP `NGSigningResponse`
  → gNB installs keys, signs SIB1, **self-verifies** it (PK_PKG is provisioned in
  the BS), then broadcasts → UE verifies under `PK_PKG`.
- *Self-contained (`--e2ibs-selfcontained`):* gNB runs Setup+KeyGen locally
  (original behaviour); UE uses the compiled-in identity. No CPKG/AMF involvement.

---

## A. `E2IBS-OAI-CN-Integration/` (top level)

| File | Change |
|------|--------|
| *(directory)* `OAI-CN-EXT-AUTH` → `E2IBS-OAI-CN-Integration` | Repo renamed. |
| `.gitmodules` | `component/dsnf` submodule renamed to `component/cpkg` (path + name + URL). |
| `component/dsnf` → `component/cpkg` | Submodule directory renamed (`git mv`). |
| `docker-compose/docker-compose-basic-nrf.yaml` | AMF env `DSNF_*` → `CPKG_*` (`API_NAME` `getKey`→`keyext`); service/image/container `dsnf` → `cpkg`. |
| `docker-compose/docker-compose-e2ibs-rfsim.yaml` | **New.** Self-contained E2E stack (core + CPKG + gNB + UE over rfsim). Uses the locally built `cpkg`/`oai-amf-e2ibs`/`oai-gnb-e2ibs`/`oai-nr-ue-e2ibs` images; shares a `pkg_share` volume (`/pkg`) for `master_pk`/`gnb_pk`/`u_bs`; sets `CPKG_*` on the AMF; preloads `libasan` for `oai_amf`; sets the UE `--thresh`; `restart: on-failure` on AMF/gNB/UE. |
| `scripts/test_e2ibs_e2e.sh` | **New.** Builds the four images, runs the CPKG crypto pre-check, brings up the stack, and asserts the E2IBS workflow markers (CPKG served a Keyext_Request, AMF got the CPKG response, gNB installed keys, UE `Sign Verified!`). Streams container logs to files so markers survive `restart`s. |
| `docker-compose/docker-compose-e2ibs-selfcontained.override.yaml` | **New.** Overlay that adds `--e2ibs-selfcontained` to the gNB and UE so the demo runs with the gNB as its own PKG (CPKG idle). |
| `docker-compose/docker-compose-e2ibs-bench.override.yaml` | **New.** Overlay putting the gNB in key-extraction benchmark mode (`--e2ibs-keyext-bench ${KEYEXT_N:-1000}`). |
| `scripts/bench_keyext.sh` | **New.** Brings up core + CPKG + gNB (no UE), has the gNB fire N Keyext requests over NGAP+REST, and prints the end-to-end delay (total / avg / min / max). |

---

## B. CPKG — `component/cpkg/` (was `dsnf`)

The old DSNF was an ECDSA certificate signer; it is now the E2IBS Core-PKG.

| File | Change |
|------|--------|
| `src/dsnf.cpp` | **Removed.** |
| `src/cert.{cpp,hpp}`, `src/sign.{cpp,hpp}`, `src/base64.{c,h}`, `src/Makefile` | **Removed** (ECDSA CA logic no longer used). |
| `src/E2IBS/` | **New.** The FourQ-based E2IBS crypto (copied from the gNB's `openair2/UTIL/SIGN/E2IBS`). |
| `src/cpkg_pkg.{c,h}` | **New.** E2IBS PKG module: `pkg_setup()` builds `PK_PKG` from `sk_PKG` and persists `master_pk`; `pkg_keyextract(nrcell_id, expiry)` derives `sk_BS`, `PK_BS`, `U_BS` (Setup+KeyGen adapted from `sign.c`). Thread-safe. |
| `src/cpkg.cpp` | **New.** Pistache REST server (was `dsnf.cpp`). Runs `pkg_setup()` at startup; exposes `POST /keyext` returning `{sk_bs, pk_bs, u_bs, expiry}` (hex). Honours `E2IBS_KEY_DIR` for `master_pk`. |
| `src/cpkg_selftest.c` | **New.** Standalone crypto round-trip check (Setup→KeyExtract→sign→verify) used as the E2E "fast pre-check". |
| `src/CMakeLists.txt` | `project(CPKG)`; builds FourQ (`make ARCH=x64`, gcc `-O1`+AVX2) and links its objects + `libb2`; builds `cpkg` (server) and `cpkg_selftest`. |
| `src/E2IBS/FourQ_64bit_and_portable/makefile` | `consts.s` rule strips `-g` DWARF/CFI/line directives so the AVX2 assembly assembles under older container `as` (bionic/focal). |
| `docker/Dockerfile` | focal base; installs `libb2-dev`; builds `cpkg`; `WORKDIR /pkg`; `CMD ["cpkg"]`. |
| `README.md` | Rewritten for the CPKG. |

---

## C. AMF — `component/oai-amf/`

Directory kept as `oai-amf`; identity/config retagged `DSNF`→`CPKG`; the signing
NGAP messages carry E2IBS key material.

| File | Change |
|------|--------|
| `src/amf-app/amf_config.hpp` | Macros `AMF_CONFIG_STRING_DSNF*` → `*_CPKG*`; members `dsnf_*` → `cpkg_*`. |
| `src/amf-app/amf_config.cpp` | Defaults, `lookupValue`, and the config log block `DSNF`→`CPKG`; default `API_NAME` `getKey`→`keyext`. |
| `etc/amf.conf` | Config section `DSNF:` → `CPKG:` (`@CPKG_*@` placeholders). |
| `src/itti/msgs/itti_msg_n2.hpp` | `itti_signing_request` now carries `nrcell_id` (replacing `public_key`/`pkey_signature`). |
| `src/ngap/ngap_app/ngap_message_callback.hpp` | `ngap_amf_handle_signing_request` extracts `NGSigningRequest.nrCellID` into the ITTI message. |
| `src/amf-app/amf_n0.{hpp,cpp}` | REST client `send_req(url, nrcell_id_hex)` posts `{"request":{"nrcell_id":…}}` to the CPKG. |
| `src/amf-app/amf_n2.cpp` | `handle_itti_message(itti_signing_request&)`: hex-encodes NRCell_ID, calls the CPKG at `cpkg_addr:port/keyext`, parses `sk_bs/pk_bs/u_bs/expiry`, builds the NGAP `NGSigningResponse`. |
| `src/ngap/ngapMsgs/NGSigningResponse.{hpp,cpp}` | Setters replaced: `setSecretKey/setPublicKey/setIdentity/setExpiry` write the new OCTET_STRING fields. |
| `src/ngap/libngap/Ngap_NGSigning{Request,Response,Failure}.{c,h}` | Regenerated from the changed grammar (see D): request carries `nrCellID`; response carries `secretKey`/`publicKey`/`identity`/`expiry`. |
| `docker/Dockerfile.amf.ubuntu18` | Adds `sudo` to the builder stage (the `build_amf` deps script calls it). |

> The AMF binary is an AddressSanitizer build; the E2E compose preloads
> `libasan` for `oai_amf` only so it starts.

---

## D. RAN gNB/UE — `E2IBS-OAI-Integration/`

### NGAP procedure (procedure code 53) — generated from definitions
| File | Change |
|------|--------|
| `openair3/NGAP/MESSAGES/ASN1/ngap-15.8.0.asn1` | Added `NGSigningRequest{nrCellID}`, `NGSigningResponse{secretKey,publicKey,identity,expiry}`, `NGSigningFailure`; procedure code 53; elementary-procedure + imports. asn1c regenerates the library at build. |
| `openair3/NGAP/MESSAGES/ASN1/ngap-15.8.0.cmake` | Added the six generated `NGAP_NGSigning*.{c,h}` to the source/header lists. |
| `openair3/NGAP/ngap_gNB_encoder.c` | Encode case for proc code 53 (initiating). |
| `openair3/NGAP/ngap_gNB_decoder.c` | Decode case for proc code 53 (successful outcome). |
| `openair3/NGAP/ngap_gNB_handlers.c` | `ngap_gNB_generate_signing_request()` builds/sends `NGSigningRequest(NRCell_ID=gNB_id)` after NG Setup (networked mode only); `ngap_gNB_handle_signing_response()` installs `sk_BS/PK_BS/U_BS` via `set_keys()`; handler-table entry at index 53. |

### Signing library — `openair2/UTIL/SIGN/`
| File | Change |
|------|--------|
| `sign.h` | Slimmed to a FourQ-free public interface (prototypes only). Added `set_keys`, `keys_ready`, and the self-contained API `set_selfcontained`/`selfcontained_mode`/`init_selfcontained_keys`. |
| `sign.c` | FourQ headers moved here (out of `sign.h`). Added `set_keys()` (install CPKG keys, persist `gnb_pk`/`u_bs`), `keys_ready()`, `init_selfcontained_keys()` (local Setup+KeyGen), the `g_selfcontained` flag; `verifySign()` loads `u_bs` only in networked mode; key files use `E2IBS_KEY_DIR`. |
| `CMakeLists.txt` | FourQ built via `add_custom_command(OUTPUT …)` so ninja can build it; `make ARCH=x64` (gcc `-O1` + AVX2); links FourQ objects (incl. `fp2_1271_AVX2.o`) + `libb2`. |
| `E2IBS/FourQ_64bit_and_portable/makefile` | Same `consts.s` directive-stripping fix as the CPKG copy (AVX2 assembles under older `as`). |

### RRC / executables
| File | Change |
|------|--------|
| `openair2/RRC/NR/rrc_gNB.c` | Removed the unconditional local `setup()`/`generateKeys()`; self-contained mode calls `init_selfcontained_keys()`, otherwise keys arrive from the CPKG; initial SIB1 signing gated on `keys_ready()`. `PK_PKG` is provisioned in the BS, so the BS **self-verifies** the SIB1 signature before broadcast and only attaches a signature that verifies. |
| `openair2/RRC/NR/L2_nr_interface.c` | `create_new_sign()` skips until `keys_ready()`; the BS **self-verifies** each freshly signed SIB1 (using its provisioned `PK_PKG`) before broadcasting. |
| `openair2/RRC/NR_UE/rrc_UE.c` | UE tolerates not-yet-signed/invalid SIB1 during the provisioning window (log + retry) instead of aborting. |
| `executables/softmodem-common.h` | New `--e2ibs-selfcontained` boolean CLI option + `e2ibs_selfcontained` field. |
| `executables/nr-softmodem.c`, `executables/nr-uesoftmodem.c` | Propagate the flag via `set_selfcontained(...)` after option parsing. |
| `CMakeLists.txt` | Global FourQ defines `-D _AVX_ -D _AVX2_ -D _ASM_` (gcc `-O1`/AVX2); links `SIGN` into `nr-softmodem`. |
| `docker/Dockerfile.base.ubuntu20` | Adds `libb2-dev` (required by the E2IBS `SIGN` library). |
| `docker/Dockerfile.gNB.ubuntu20`, `docker/Dockerfile.nrUE.ubuntu20` | Add `libb2-1` to the runtime images. |

---

## How to run

```bash
# Networked E2E (Core-PKG ↔ base station), builds images then verifies the chain:
cd E2IBS-OAI-CN-Integration
./scripts/test_e2ibs_e2e.sh              # SKIP_BUILD=1 to reuse images; KEEP_UP=1 to leave it running

# Self-contained mode (gNB is its own PKG) — add to the gNB and UE options:
#   USE_ADDITIONAL_OPTIONS: ... --e2ibs-selfcontained

# Key-extraction end-to-end delay benchmark (gNB sends N=1000 Keyext requests):
cd E2IBS-OAI-CN-Integration
KEYEXT_N=1000 ./scripts/bench_keyext.sh
```

The gNB benchmark flag is `--e2ibs-keyext-bench N`; the result is logged as
`E2IBS KEYEXT BENCH RESULT: N requests, total X ms, avg Y us/req end-to-end (min …, max …)`.
