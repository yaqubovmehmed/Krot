# Release process

1. Confirm `main` is green: the `security` workflow must pass.
2. Update the version in `src\krot.ps1`, `README.md`, and `CHANGELOG.md`.
3. Run `powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\build.ps1`.
   This verifies the package and creates `dist\krot-vX.Y.Z.zip`.
4. Run `tools\Verify.cmd` from an extracted copy of the ZIP.
5. Commit, tag, and push:

   ```powershell
   git add -A
   git commit -m "Release vX.Y.Z"
   git tag -a vX.Y.Z -m "Krot vX.Y.Z"
   git push origin main --follow-tags
   ```

6. Create a GitHub Release from the tag.
7. Attach `dist\krot-vX.Y.Z.zip` to the release.
8. Paste the contents of `SHA256SUMS.txt` into the release notes.
9. Verify the published asset by downloading it and running `tools\Verify.cmd`.

Only the latest release is supported.
