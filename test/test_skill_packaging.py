"""Check bundled Skill coverage with Eask's offline file resolver."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = [Path("scripts/analyze-gptel-log.py"), Path("scripts/niwa-claude-policy.mjs")]


class SkillPackagingTests(unittest.TestCase):
    def test_eask_selects_bundled_skill_files(self):
        # Eask initializes workspace state even for `files`. Keep it out of
        # both the real checkout and the developer's package directories.
        with tempfile.TemporaryDirectory(prefix="niwa-skill-package-") as tmp:
            stage = Path(tmp).resolve()
            eask = shutil.which("eask")
            if not eask:
                # Resolve the cached executable before isolating HOME. Do not
                # let npx install the package, even from its offline cache.
                resolved = subprocess.run(
                    ["npx", "--offline", "--no", "--package=@emacs-eask/cli",
                     "-c", "command -v eask"],
                    cwd=stage,
                    env={**os.environ, "npm_config_userconfig": os.devnull,
                         "npm_config_logs_max": "0", "npm_config_update_notifier": "false"},
                    capture_output=True,
                    text=True,
                    timeout=30,
                )
                self.assertEqual(resolved.returncode, 0, resolved.stderr)
                eask = resolved.stdout.strip()
            home = stage / "home"
            home.mkdir()
            for name in ("Eask", "niwa.el"):
                shutil.copyfile(ROOT / name, stage / name)
            skills = stage / "skills"
            shutil.copytree(ROOT / "skills", skills)
            expected = {path for path in skills.rglob("*") if path.is_file()}
            self.assertTrue(any(p.name == "SKILL.md" for p in expected))
            (stage / "scripts").mkdir()
            for script in SCRIPTS:
                shutil.copyfile(ROOT / script, stage / script)
                expected.add(stage / script)

            env = {**os.environ, "HOME": str(home), "XDG_RUNTIME_DIR": str(home)}
            for name in ("CACHE", "CONFIG", "DATA", "STATE"):
                env[f"XDG_{name}_HOME"] = str(home / name.lower())
            result = subprocess.run(
                [os.path.abspath(eask), "files", "--quick", "--no-color", "--verbose", "1"],
                cwd=stage,
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                timeout=30,
            )
            self.assertEqual(result.returncode, 0, result.stdout)
            selected = set(result.stdout.splitlines())
            missing = sorted(
                str(path.relative_to(stage)) for path in expected if str(path) not in selected
            )
            self.assertEqual(missing, [], "Bundled Skill files or dependencies missing from Eask")

    def test_documented_straight_recipe_includes_scripts(self):
        readme = (ROOT / "README.md").read_text(encoding="utf-8")
        recipe = readme.partition("(straight-use-package")[2].partition("```")[0]
        self.assertRegex(recipe, r'\("scripts"\s+[^()]*"scripts/analyze-gptel-log\.py"')
        self.assertRegex(recipe, r'\("scripts"\s+[^()]*"scripts/niwa-claude-policy\.mjs"')


if __name__ == "__main__":
    unittest.main()
