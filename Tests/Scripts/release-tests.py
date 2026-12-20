"""Exercise release failure recovery without building or publishing real assets."""
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest

SOURCE_ROOT = Path(__file__).resolve().parents[2]


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="VJDeck release tests ")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.repo = self.root / "repo"
        self.repo.mkdir()
        self.remote = self.root / "origin.git"
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.log = self.root / "commands.log"
        self.env = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}",
                        TEST_LOG=str(self.log), TEST_MARKERS=str(self.root / "releases"))
        self.git("init", "--initial-branch=main")
        self.git("config", "user.email", "release-test@example.com")
        self.git("config", "user.name", "Release Test")
        self.git("config", "commit.gpgsign", "false")
        self.git("config", "tag.gpgsign", "false")
        subprocess.run(["git", "init", "--bare", str(self.remote)], check=True, capture_output=True)
        (self.repo / "scripts").mkdir()
        for name in ["release.sh", "build-dmg.sh"]:
            shutil.copy2(SOURCE_ROOT / "scripts" / name, self.repo / "scripts" / name)
        # The weak-link check reads the executables' load commands, and the fixture app has none.
        check = self.repo / "scripts/check-weak-frameworks.sh"
        check.write_text("#!/bin/bash\n"
                         "printf 'check-weak-frameworks %s\\n' \"$*\" >> \"$TEST_LOG\"\n"
                         "[ \"${TEST_STRONG_LINK:-0}\" != 1 ] || "
                         "{ echo 'MusicUnderstanding: strongly linked' >&2; exit 1; }\n")
        check.chmod(0o755)
        (self.repo / "Resources").mkdir()
        self.info = self.repo / "Resources/Info.plist"
        self.info.write_bytes(plistlib.dumps({"CFBundleShortVersionString": "1.5.4", "CFBundleVersion": "1.5.4"}))
        (self.repo / ".gitignore").write_text("build/\n")
        (self.repo / "CHANGELOG.md").write_text("# Changelog\n\n## [1.5.5] - 2026-10-09\n\nUpdate notes.\n")
        self.git("add", ".")
        self.git("commit", "-m", "Fixture")
        self.git("remote", "add", "origin", str(self.remote))
        self.git("push", "-u", "origin", "main")
        self.initial_head = self.git("rev-parse", "HEAD")
        # Releases are recorded per repository. TEST_READONLY and TEST_FAIL_PUBLISH name the repository.
        self.stub("gh", r'''
printf 'gh %s\n' "$*" >> "$TEST_LOG"
repo=""
prev=""
for arg in "$@"; do [ "$prev" = -R ] && repo=$arg; prev=$arg; done
mkdir -p "$TEST_MARKERS"
marker="$TEST_MARKERS/$(printf '%s' "$repo" | tr / _)"
case "$1 $2" in
  'auth status') exit 0 ;;
  'api repos/'*)
    if [ "$2" = "repos/${TEST_READONLY:-none}" ]; then echo false; else echo true; fi ;;
  'release view') [ -f "$marker" ] ;;
  'release create')
    if [ "$repo" = "${TEST_FAIL_PUBLISH:-none}" ]; then
      [ "${TEST_PARTIAL:-0}" != 1 ] || touch "$marker"
      exit 1
    fi
    touch "$marker" ;;
  *) exit 1 ;;
esac
''')
        # ARCHS=x86_64 is the separate Intel build: no Chromium unless TEST_INTEL_CEF=1.
        self.stub("xcodebuild", r'''
printf 'xcodebuild %s\n' "$*" >> "$TEST_LOG"
[ "${TEST_FAIL_BUILD:-0}" != 1 ] || exit 2
intel=0
while [ "$#" -gt 0 ]; do
  if [ "$1" = -derivedDataPath ]; then derived=$2; shift; fi
  [ "$1" != ARCHS=x86_64 ] || intel=1
  shift
done
app="$derived/Build/Products/Release/VJDeck.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Frameworks" "$app/Contents/Resources"
printf 'executable fixture\n' > "$app/Contents/MacOS/VJDeck"
for lib in libavcodec libavfilter libavformat libavutil libswresample libswscale; do
  printf 'dylib fixture\n' > "$app/Contents/Frameworks/$lib.dylib"
done
printf 'ffmpeg fixture\n' > "$app/Contents/Resources/ffmpeg"
[ "${TEST_NO_DENO:-0}" = 1 ] || printf 'deno fixture\n' > "$app/Contents/Helpers/deno"
[ "$intel" = 1 ] && [ "${TEST_INTEL_NO_UPDATE_HELPER:-0}" = 1 ] \
  || printf 'helper fixture\n' > "$app/Contents/Helpers/VJDeckUpdateSwap"
chmod 755 "$app/Contents/MacOS/VJDeck" "$app/Contents/Resources/ffmpeg" "$app"/Contents/Helpers/*
cp Resources/Info.plist "$app/Contents/Info.plist"
[ "$intel" = 0 ] || [ "${TEST_INTEL_CEF:-0}" = 1 ] || exit 0
mkdir -p "$app/Contents/Frameworks/Chromium Embedded Framework.framework/Versions/A/Libraries"
ln -s A "$app/Contents/Frameworks/Chromium Embedded Framework.framework/Versions/Current"
ln -s Versions/Current/Libraries "$app/Contents/Frameworks/Chromium Embedded Framework.framework/Libraries"
touch "$app/Contents/Frameworks/Chromium Embedded Framework.framework/Libraries/libcef_sandbox.dylib"
''')
        # `lipo -archs FILE`: x86_64 inside the Intel build's DerivedData, arm64 elsewhere.
        # TEST_INTEL_ARM64_DENO=1 leaves the Apple silicon Deno in the Intel app.
        self.stub("lipo", r'''
printf 'lipo %s\n' "$*" >> "$TEST_LOG"
case "$2" in
  */DerivedData-x86_64/*/Helpers/deno) [ "${TEST_INTEL_ARM64_DENO:-0}" = 1 ] && echo arm64 || echo x86_64 ;;
  */DerivedData-x86_64/*) echo x86_64 ;;
  *) echo arm64 ;;
esac
''')
        self.stub("codesign", r'''
printf 'codesign %s\n' "$*" >> "$TEST_LOG"
case "$*" in *libcef_sandbox.dylib) [ "${TEST_BAD_SANDBOX_LIB:-0}" != 1 ] ;; esac
# Release-script CDHash lookup: a fixed hash per part, printed to stderr like codesign.
if [ "$1" = -d ] && [ "$2" = -vvv ]; then
  case "$*" in
    *.framework) echo "CDHash=839e1ec4967628e59f059784a31af07445e2bc3f" >&2 ;;
    */deno) echo "CDHash=9a40af4080d33ad2c8a64c86265e0571ebce2e19" >&2 ;;
  esac
fi
''')
        self.stub("hdiutil", r'''
printf 'hdiutil %s\n' "$*" >> "$TEST_LOG"
for arg in "$@"; do case "$arg" in *.dmg) printf 'fixture dmg\n' > "$arg" ;; esac; done
''')

    def supplied_app(self):
        """An already built app with the files build-dmg.sh requires, for --app."""
        app = self.root / "Supplied/VJDeck.app"
        contents = app / "Contents"
        for name in ["MacOS/VJDeck", "Resources/ffmpeg", "Helpers/deno", "Helpers/VJDeckUpdateSwap"] + [
                f"Frameworks/{lib}.dylib" for lib in
                ["libavcodec", "libavfilter", "libavformat", "libavutil", "libswresample", "libswscale"]]:
            path = contents / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("fixture\n")
            path.chmod(0o755)
        return app

    def stub(self, name, script):
        path = self.bin / name
        path.write_text("#!/bin/bash\nset -eu\n" + script)
        path.chmod(0o755)

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.repo, check=True,
                              capture_output=True, text=True).stdout.strip()

    def release(self, *args, **changes):
        return subprocess.run(["bash", "scripts/release.sh", *(args or ["patch"])],
                              cwd=self.repo, env=dict(self.env, **changes),
                              capture_output=True, text=True, timeout=20)

    def version(self):
        return plistlib.loads(self.info.read_bytes())["CFBundleShortVersionString"]

    def test_missing_changelog_stops_even_dry_run(self):
        (self.repo / "CHANGELOG.md").write_text("## [1.5.4]\nOld notes.\n")
        result = self.release("patch", "--dry-run")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("add a ## [1.5.5] section", result.stderr)
        self.assertEqual(self.version(), "1.5.4")
        self.assertFalse(self.log.exists())

    def test_empty_notes_are_rejected(self):
        (self.repo / "CHANGELOG.md").write_text("## [1.5.5]\n\n## [1.5.4]\nOld notes.\n")
        result = self.release("patch", "--dry-run")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must contain release notes", result.stderr)

    def test_dry_run_does_not_build_or_publish(self):
        result = self.release("patch", "--dry-run")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Next version:    1.5.5", result.stdout)
        self.assertIn("Assets:          VJDeck.dmg, VJDeck-1.5.5.zip, VJDeck-1.5.5-slim.zip, "
                      "VJDeck-1.5.5-components.json, VJDeck-1.5.5-CEF.zip, VJDeck-1.5.5-Deno.zip, "
                      "VJDeck-Intel.dmg, VJDeck-1.5.5-x86_64.zip", result.stdout)
        self.assertEqual(self.version(), "1.5.4")
        self.assertFalse(self.log.exists())

    def test_write_access_is_checked_before_version_change(self):
        result = self.release(TEST_READONLY="vjdeck/app")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("needs write access to vjdeck/app", result.stderr)
        self.assertEqual(self.version(), "1.5.4")
        self.assertEqual(self.git("rev-parse", "HEAD"), self.initial_head)
        self.assertNotIn("xcodebuild", self.log.read_text())

    def test_existing_release_stops_before_version_change(self):
        markers = self.root / "releases"
        markers.mkdir()
        (markers / "vjdeck_app").touch()
        result = self.release()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("release already exists in vjdeck/app: v1.5.5", result.stderr)
        self.assertEqual(self.version(), "1.5.4")

    def test_release_is_not_mirrored_to_the_site_repository(self):
        result = self.release()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("vjdeck/site", self.log.read_text())
        self.assertNotIn("vjdeck/site", result.stdout)

    def test_build_failure_restores_version_without_committing(self):
        result = self.release(TEST_FAIL_BUILD="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("version file was restored", result.stderr)
        self.assertEqual(self.version(), "1.5.4")
        self.assertEqual(self.git("rev-parse", "HEAD"), self.initial_head)
        self.assertEqual(self.git("status", "--porcelain"), "")

    def test_publish_failure_keeps_assets_and_prints_completion_commands(self):
        result = self.release(TEST_FAIL_PUBLISH="vjdeck/app")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("git push --atomic origin main v1.5.5", result.stderr)
        self.assertRegex(result.stderr, r"gh release create v1\.5\.5 .+ -R vjdeck/app --title v1\.5\.5 --notes-file")
        self.assertEqual(self.version(), "1.5.5")
        self.assertEqual(self.git("rev-parse", "HEAD"), self.git("rev-parse", "origin/main"))
        self.assertTrue((self.repo / "build/release/VJDeck-1.5.5.zip").exists())
        self.assertTrue((self.repo / "build/release/VJDeck.dmg").exists())

    def test_partial_publish_prints_upload_and_notes_recovery(self):
        result = self.release(TEST_FAIL_PUBLISH="vjdeck/app", TEST_PARTIAL="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertRegex(result.stderr, r"gh release upload v1\.5\.5 .+ -R vjdeck/app --clobber")
        self.assertIn("gh release edit v1.5.5 -R vjdeck/app", result.stderr)

    def test_push_failure_keeps_local_commit_and_prints_recovery(self):
        hook = self.remote / "hooks/pre-receive"
        hook.write_text("#!/bin/sh\nexit 1\n")
        hook.chmod(0o755)
        result = self.release()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.version(), "1.5.5")
        self.assertEqual(self.git("rev-parse", "origin/main"), self.initial_head)
        self.assertEqual(self.git("rev-parse", "v1.5.5^{}"), self.git("rev-parse", "HEAD"))
        self.assertIn("git push --atomic origin main v1.5.5", result.stderr)
        self.assertNotIn("gh release create", self.log.read_text())

    def test_success_uses_shared_build_and_matching_zip_and_notes(self):
        result = self.release()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Published https://github.com/vjdeck/app/releases/tag/v1.5.5", result.stdout)
        self.assertEqual(self.version(), "1.5.5")
        log = self.log.read_text()
        # One Apple silicon build and one separate Intel build, each with its own DMG.
        self.assertEqual(log.count("xcodebuild "), 2)
        self.assertEqual(log.count("hdiutil "), 2)
        self.assertIn("VJDeck-1.5.5.zip", log)
        creates = [line for line in log.splitlines() if line.startswith("gh release create")]
        self.assertEqual([line.split(" -R ")[1].split()[0] for line in creates], ["vjdeck/app"])
        self.assertEqual((self.repo / "build/release/notes-1.5.5.md").read_text().strip(), "Update notes.")
        extracted = self.root / "extracted"
        subprocess.run(["/usr/bin/ditto", "-x", "-k", str(self.repo / "build/release/VJDeck-1.5.5.zip"), str(extracted)], check=True)
        version = plistlib.loads((extracted / "VJDeck.app/Contents/Info.plist").read_bytes())["CFBundleShortVersionString"]
        self.assertEqual(version, "1.5.5")

    def test_parts_ship_beside_a_slim_zip_with_their_manifest(self):
        result = self.release()
        self.assertEqual(result.returncode, 0, result.stderr)
        out = self.repo / "build/release"
        create = next(line for line in self.log.read_text().splitlines() if line.startswith("gh release create"))
        for name in ["VJDeck.dmg", "VJDeck-1.5.5.zip", "VJDeck-1.5.5-slim.zip", "VJDeck-1.5.5-components.json",
                     "VJDeck-1.5.5-CEF.zip", "VJDeck-1.5.5-Deno.zip"]:
            self.assertIn(str(out / name), create)
        manifest = json.loads((out / "VJDeck-1.5.5-components.json").read_text())
        self.assertEqual(manifest, {"format": 1, "slim": "VJDeck-1.5.5-slim.zip", "components": [
            {"name": "CEF", "path": "Contents/Frameworks/Chromium Embedded Framework.framework",
             "cdhash": "839e1ec4967628e59f059784a31af07445e2bc3f", "asset": "VJDeck-1.5.5-CEF.zip"},
            {"name": "Deno", "path": "Contents/Helpers/deno",
             "cdhash": "9a40af4080d33ad2c8a64c86265e0571ebce2e19", "asset": "VJDeck-1.5.5-Deno.zip"},
        ]})
        self.assertFalse((out / "slim").exists())

        def unpack(name):
            folder = self.root / name
            subprocess.run(["/usr/bin/ditto", "-x", "-k", str(out / name), str(folder)], check=True)
            return folder
        slim = unpack("VJDeck-1.5.5-slim.zip") / "VJDeck.app/Contents"
        self.assertTrue((slim / "Info.plist").exists())
        self.assertFalse((slim / "Frameworks/Chromium Embedded Framework.framework").exists())
        self.assertFalse((slim / "Helpers/deno").exists())
        self.assertTrue((unpack("VJDeck-1.5.5-CEF.zip") / "Chromium Embedded Framework.framework/Libraries").is_symlink())
        self.assertEqual((unpack("VJDeck-1.5.5-Deno.zip") / "deno").read_text(), "deno fixture\n")
        full = unpack("VJDeck-1.5.5.zip") / "VJDeck.app/Contents"
        self.assertTrue((full / "Helpers/deno").exists(), "the full zip keeps every part")

    def test_intel_app_ships_as_its_own_dmg_and_zip_without_chromium(self):
        result = self.release()
        self.assertEqual(result.returncode, 0, result.stderr)
        out = self.repo / "build/release"
        log = self.log.read_text()
        intel_builds = [line for line in log.splitlines() if line.startswith("xcodebuild ") and "ARCHS=x86_64" in line]
        self.assertEqual(len(intel_builds), 1)
        self.assertIn("DerivedData-x86_64", intel_builds[0])
        create = next(line for line in log.splitlines() if line.startswith("gh release create"))
        for name in ["VJDeck-Intel.dmg", "VJDeck-1.5.5-x86_64.zip"]:
            self.assertIn(str(out / name), create)
        self.assertTrue((out / "VJDeck-Intel.dmg").exists())
        intel = self.root / "intel"
        subprocess.run(["/usr/bin/ditto", "-x", "-k", str(out / "VJDeck-1.5.5-x86_64.zip"), str(intel)], check=True)
        contents = intel / "VJDeck.app/Contents"
        self.assertEqual(plistlib.loads((contents / "Info.plist").read_bytes())["CFBundleShortVersionString"], "1.5.5")
        self.assertFalse((contents / "Frameworks/Chromium Embedded Framework.framework").exists())

    def test_intel_app_with_chromium_stops_before_committing(self):
        result = self.release(TEST_INTEL_CEF="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must not contain Chromium Embedded Framework", result.stderr)
        self.assertEqual(self.version(), "1.5.4")
        self.assertEqual(self.git("rev-parse", "HEAD"), self.initial_head)
        self.assertNotIn("gh release create", self.log.read_text())

    def test_intel_app_with_apple_silicon_code_stops_before_committing(self):
        result = self.release(TEST_INTEL_ARM64_DENO="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Contents/Helpers/deno has no x86_64 code", result.stderr)
        self.assertEqual(self.version(), "1.5.4")
        self.assertNotIn("gh release create", self.log.read_text())

    def test_intel_app_without_the_update_helper_stops_before_committing(self):
        result = self.release(TEST_INTEL_NO_UPDATE_HELPER="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing Contents/Helpers/VJDeckUpdateSwap", result.stderr)
        self.assertFalse((self.repo / "build/release/VJDeck-Intel.dmg").exists())
        self.assertEqual(self.version(), "1.5.4")
        self.assertEqual(self.git("rev-parse", "HEAD"), self.initial_head)
        self.assertNotIn("gh release create", self.log.read_text())

    def test_missing_part_stops_before_committing(self):
        result = self.release(TEST_NO_DENO="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing Contents/Helpers/deno", result.stderr)
        self.assertFalse((self.repo / "build/release/slim").exists(), "the staging copy is removed")
        self.assertEqual(self.version(), "1.5.4")
        self.assertEqual(self.git("rev-parse", "HEAD"), self.initial_head)
        self.assertNotIn("gh release create", self.log.read_text())

    def test_packaging_an_app_without_the_cef_sandbox_library_fails_before_signing(self):
        app = self.supplied_app()
        (app / "Contents/Frameworks/Chromium Embedded Framework.framework/Libraries").mkdir(parents=True)
        result = subprocess.run(["bash", "scripts/build-dmg.sh", "--app", str(app), "--output", str(self.root / "out.dmg")],
                                cwd=self.repo, env=self.env, capture_output=True, text=True, timeout=20)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("libcef_sandbox.dylib", result.stderr)
        log = self.log.read_text() if self.log.exists() else ""
        self.assertNotIn("codesign", log)
        self.assertNotIn("hdiutil", log)
        self.assertFalse((self.root / "out.dmg").exists())

    def test_packaging_an_app_with_an_invalid_cef_sandbox_library_fails_before_signing(self):
        app = self.supplied_app()
        libraries = app / "Contents/Frameworks/Chromium Embedded Framework.framework/Libraries"
        libraries.mkdir(parents=True)
        (libraries / "libcef_sandbox.dylib").write_text("not code")
        result = subprocess.run(["bash", "scripts/build-dmg.sh", "--app", str(app), "--output", str(self.root / "out.dmg")],
                                cwd=self.repo, env=dict(self.env, TEST_BAD_SANDBOX_LIB="1"),
                                capture_output=True, text=True, timeout=20)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("invalid code signature", result.stderr)
        log = self.log.read_text()
        self.assertNotIn("codesign --force", log)
        self.assertNotIn("hdiutil", log)
        self.assertFalse((self.root / "out.dmg").exists())

    def test_packaging_a_strongly_linked_app_fails_before_signing(self):
        app = self.supplied_app()
        libraries = app / "Contents/Frameworks/Chromium Embedded Framework.framework/Libraries"
        libraries.mkdir(parents=True)
        (libraries / "libcef_sandbox.dylib").write_text("fixture")
        result = subprocess.run(["bash", "scripts/build-dmg.sh", "--app", str(app), "--output", str(self.root / "out.dmg")],
                                cwd=self.repo, env=dict(self.env, TEST_STRONG_LINK="1"),
                                capture_output=True, text=True, timeout=20)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("MusicUnderstanding", result.stderr)
        log = self.log.read_text()
        self.assertIn(f"check-weak-frameworks {app}", log)
        self.assertNotIn("codesign", log)
        self.assertNotIn("hdiutil", log)
        self.assertFalse((self.root / "out.dmg").exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
