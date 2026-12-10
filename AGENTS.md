# Local application signing

- Every local Kapp build and installation must reuse the existing persistent `Kapp Local Development` signing identity managed by `scripts/sign.py`. Its certificate and private key live outside the repository under `~/Library/Application Support/Kapp/Development`.
- Never use ad-hoc signing for a local build or update. Do not set `KAPP_SIGNING_IDENTITY=-`, run `codesign --sign -`, or copy CI's ad-hoc signing configuration into a local installation workflow.
- Build local updates with the persistent signer:

  ```sh
  env -u KAPP_SIGNING_IDENTITY bash scripts/build.sh --configuration release
  ```

- Before replacing `/Applications/Kapp.app`, verify the new bundle with `codesign --verify --strict` and inspect its designated requirement with `codesign -dr -`. It must identify the persistent certificate rather than a build-specific `cdhash`. Preserve the signing identity across updates.
- If the persistent identity is missing or signing fails, stop and explain the problem. Do not silently generate a replacement identity, fall back to ad-hoc signing, or reset privacy permissions as a workaround.
- Never commit the private key, signing keychain, or its password. CI/release signing is separate from this local installation policy.
