"""scripts/check_gate_wiring.py: inject each defect, see it fail by name, fix it, pass."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

import check_gate_wiring as wiring
from gitfixture import REPO_ROOT, TempDirTestCase

KNOWN_BATS = frozenset({"tests/test_alpha.bats"})
KNOWN_TOOLING = frozenset({"test_tool"})
MAKEFILE = (
    "check: ## Blocking gate: lint and test\n\t@make lint & make test\n"
    "lint: ## Blocking gate: shellcheck\n\tshellcheck x.sh\n"
    "test: ## Blocking gate: bats\n\tbats tests/\n"
    "gate: ## Blocking gate: everything\n\tbash scripts/gate.sh\n"
    "helper: ## Advisory: uses tool\n\tpython3 scripts/tool.py\n"
)
GATE_SH = '#!/bin/sh\nstages="check"\nfor s in $stages; do make -s $s; done\n'
DOC_TARGETS = (
    "doc-facts-check: ## Blocking gate: facts\n\tpython3 scripts/doc_facts.py\n"
    "doc-refs-check: ## Blocking gate: refs\n\tpython3 scripts/check_doc_refs.py\n"
    "test-doc-checks: ## Blocking gate: doc tests\n\tpython3 -m unittest test_doc_checks_repo\n"
)
DOC_STAGES = "doc-facts-check doc-refs-check test-doc-checks"


def doc_gate_sh(docs_only: str = DOC_STAGES) -> str:
    """Return a gate.sh with the doc stages in the full list and the given docs-only list."""
    return (
        f'#!/bin/sh\nstages="{DOC_STAGES} check"\n'
        f'if [ "$1" = --docs-only ]; then\n  stages="{docs_only}"\nfi\n'
        "for s in $stages; do make -s $s; done\n"
    )


class WiringTestCase(TempDirTestCase):
    """The fixture follows autopilot's layout with a Makefile, scripts, one bats file and one tooling test."""

    def setUp(self) -> None:
        """Create the fixture repo in the test's temporary directory."""
        super().setUp()
        root = self.tmp_path
        (root / "Makefile").write_text(MAKEFILE)
        (root / "scripts").mkdir()
        (root / "scripts" / "gate.sh").write_text(GATE_SH)
        (root / "scripts" / "tool.py").write_text("print('tool')\n")
        (root / "scripts" / "remove-crontab-entries.sh").write_text("#!/bin/sh\n")
        (root / "tests" / "tooling").mkdir(parents=True)
        (root / "tests" / "test_alpha.bats").write_text('@test "alpha" {\n  true\n}\n')
        (root / "tests" / "tooling" / "test_tool.py").write_text(
            "import unittest\n\nclass ToolTest(unittest.TestCase):\n"
            "    def test_tool(self) -> None:\n        self.assertTrue(True)\n"
        )
        self.root = root

    def add_doc_stages(self, docs_only: str = DOC_STAGES) -> None:
        """Add the doc targets to the Makefile and a docs-only list to gate.sh."""
        (self.root / "Makefile").write_text(MAKEFILE + DOC_TARGETS)
        (self.root / "scripts" / "gate.sh").write_text(doc_gate_sh(docs_only))

    def bats_problems(self) -> list[str]:
        return wiring.check_bats_files(self.root, KNOWN_BATS)

    def tooling_problems(self) -> list[str]:
        return wiring.check_tooling_tests(self.root, sys.executable, KNOWN_TOOLING)


class BatsFilesTest(WiringTestCase):
    """(a) The gate never runs bats tests outside tests/*.bats. All known bats files must exist."""

    def test_clean_fixture_has_no_bats_problems(self) -> None:
        self.assertEqual(self.bats_problems(), [])

    def test_bats_file_in_a_subdirectory_fails_by_name_then_passes_when_moved(self) -> None:
        nested = self.root / "tests" / "unit" / "test_nested.bats"
        nested.parent.mkdir()
        nested.write_text('@test "nested" {\n  true\n}\n')
        self.assertEqual(
            self.bats_problems(),
            ["bats tests that `bats tests/` does not run: tests/unit/test_nested.bats"],
        )
        nested.rename(self.root / "tests" / "test_nested.bats")
        self.assertEqual(self.bats_problems(), [])

    def test_bats_tests_in_a_non_bats_file_fail(self) -> None:
        (self.root / "tests" / "test_beta.sh").write_text('@test "beta" {\n  true\n}\n')
        self.assertEqual(
            self.bats_problems(), ["bats tests that `bats tests/` does not run: tests/test_beta.sh"]
        )

    def test_missing_known_bats_file_fails(self) -> None:
        (self.root / "tests" / "test_alpha.bats").unlink()
        self.assertEqual(self.bats_problems(), ["known bats file missing: tests/test_alpha.bats"])


class ToolingTestsTest(WiringTestCase):
    """(b) unittest collects every tooling test module."""

    def test_clean_fixture_has_no_tooling_problems(self) -> None:
        self.assertEqual(self.tooling_problems(), [])

    def test_uncollected_module_fails_by_name_then_passes_when_renamed(self) -> None:
        stray = self.root / "tests" / "tooling" / "tool_checks.py"
        stray.write_text(
            "import unittest\n\nclass StrayTest(unittest.TestCase):\n"
            "    def test_stray(self) -> None:\n        pass\n"
        )
        problems = self.tooling_problems()
        self.assertEqual(len(problems), 1)
        self.assertIn("tests/tooling/tool_checks.py", problems[0])
        stray.rename(self.root / "tests" / "tooling" / "test_stray.py")
        self.assertEqual(self.tooling_problems(), [])

    def test_module_imported_by_a_collected_module_counts_as_collected(self) -> None:
        (self.root / "tests" / "tooling" / "shared_cases.py").write_text(
            "import unittest\n\nclass SharedCases(unittest.TestCase):\n"
            "    def test_shared(self) -> None:\n        pass\n"
        )
        (self.root / "tests" / "tooling" / "test_tool.py").write_text(
            "from shared_cases import SharedCases\n\nclass ToolTest(SharedCases):\n    pass\n"
        )
        self.assertEqual(self.tooling_problems(), [])

    def test_import_error_is_reported(self) -> None:
        (self.root / "tests" / "tooling" / "test_broken.py").write_text("def broken(:\n")
        problems = self.tooling_problems()
        self.assertEqual(len(problems), 1)
        self.assertIn("unittest collection failed", problems[0])

    def test_missing_known_module_fails(self) -> None:
        problems = wiring.check_tooling_tests(
            self.root, sys.executable, frozenset({"test_missing"})
        )
        self.assertEqual(
            problems, ["known tooling test module missing from collection: test_missing"]
        )


class ScriptsReferencedTest(WiringTestCase):
    """(c) Every nonexempt script must have a reference. Each operator-script exemption must match a file."""

    def test_orphan_script_fails_by_name_then_passes_when_referenced(self) -> None:
        (self.root / "scripts" / "orphan.py").write_text("print('x')\n")
        self.assertEqual(
            wiring.check_scripts_referenced(self.root),
            ["orphan script (not referenced by Makefile, hooks or scripts): scripts/orphan.py"],
        )
        (self.root / "Makefile").write_text(
            MAKEFILE + "orphan: ## Advisory\n\tpython3 scripts/orphan.py\n"
        )
        self.assertEqual(wiring.check_scripts_referenced(self.root), [])

    def test_script_referenced_only_by_python_import_is_referenced(self) -> None:
        (self.root / "scripts" / "helpers_mod.py").write_text("X = 1\n")
        (self.root / "scripts" / "tool.py").write_text("from helpers_mod import X\nprint(X)\n")
        self.assertEqual(wiring.check_scripts_referenced(self.root), [])

    def test_reference_inside_a_comment_does_not_count(self) -> None:
        (self.root / "scripts" / "ghost.py").write_text("print('x')\n")
        (self.root / "Makefile").write_text(MAKEFILE + "# see scripts/ghost.py\n")
        self.assertEqual(len(wiring.check_scripts_referenced(self.root)), 1)

    def test_stale_operator_script_exemption_fails(self) -> None:
        (self.root / "scripts" / "remove-crontab-entries.sh").unlink()
        self.assertEqual(
            wiring.check_scripts_referenced(self.root),
            [
                "stale operator-script exemption: "
                "scripts/remove-crontab-entries.sh does not exist"
            ],
        )


class BlockingTargetsTest(WiringTestCase):
    """(d) Each Blocking-gate target must be a gate.sh stage or a target that a stage's recipe calls."""

    def test_targets_reached_through_a_recipe_count_as_wired(self) -> None:
        self.assertEqual(wiring.check_blocking_targets_wired(self.root), [])

    def test_unwired_blocking_target_fails_then_passes_when_added_to_gate(self) -> None:
        (self.root / "Makefile").write_text(
            MAKEFILE + "test-tooling: ## Blocking gate: unittest\n\tpython3 -m unittest\n"
        )
        problems = wiring.check_blocking_targets_wired(self.root)
        self.assertEqual(len(problems), 1)
        self.assertIn("'test-tooling'", problems[0])
        (self.root / "scripts" / "gate.sh").write_text(
            GATE_SH.replace('stages="check"', 'stages="test-tooling check"')
        )
        self.assertEqual(wiring.check_blocking_targets_wired(self.root), [])

    def test_hyphenated_name_does_not_wire_its_suffix(self) -> None:
        (self.root / "scripts" / "gate.sh").write_text(
            GATE_SH.replace('stages="check"', 'stages="gate-wiring-check"')
        )
        problems = wiring.check_blocking_targets_wired(self.root)
        self.assertEqual(
            sorted(p.split("'")[1] for p in problems), ["check", "lint", "test"]
        )

    def test_blocking_target_named_only_in_a_string_fails_by_name(self) -> None:
        cases = {
            "scripts/gate.sh": GATE_SH.replace(
                "for s", 'echo "gate: docs-only change; skipping test-tooling"\nfor s'
            ),
            "scripts/merge_gate.py": 'MESSAGE = "run make test-tooling before the merge"\n',
        }
        (self.root / "Makefile").write_text(
            MAKEFILE + "test-tooling: ## Blocking gate: unittest\n\tpython3 -m unittest\n"
        )
        for path, text in cases.items():
            with self.subTest(path=path):
                (self.root / "scripts" / "gate.sh").write_text(GATE_SH)
                (self.root / path).write_text(text)
                self.assertEqual(
                    wiring.check_blocking_targets_wired(self.root),
                    ["blocking target 'test-tooling' is not a stage in scripts/gate.sh "
                     "or called by a stage's recipe"],
                )

    def test_gate_recipe_that_skips_gate_script_fails(self) -> None:
        (self.root / "Makefile").write_text(
            MAKEFILE.replace("\tbash scripts/gate.sh\n", "\tmake -s check\n")
        )
        self.assertEqual(
            wiring.check_blocking_targets_wired(self.root),
            ["Makefile `gate` recipe does not run scripts/gate.sh"],
        )

    def test_gate_script_without_stage_list_fails_closed(self) -> None:
        gate_sh = self.root / "scripts" / "gate.sh"
        gate_sh.write_text("#!/bin/sh\nmake -s check\n")
        with self.subTest(case="no stages line"):
            self.assertEqual(
                wiring.check_blocking_targets_wired(self.root),
                ['scripts/gate.sh has no stages="..." list'],
            )
        gate_sh.unlink()
        with self.subTest(case="gate.sh missing"):
            self.assertEqual(
                wiring.check_blocking_targets_wired(self.root),
                ['scripts/gate.sh has no stages="..." list'],
            )

    def test_stage_list_is_the_full_list_not_the_docs_only_subset(self) -> None:
        gate_text = 'stages="lint test"\nif [ "$d" = 1 ]; then\n  stages="lint"\nfi\n'
        self.assertEqual(wiring.gate_stages(gate_text), ["lint", "test"])

    def test_make_calls_skip_options_and_assignments(self) -> None:
        recipe = '\t@make lint & pid=$$!; $(MAKE) -C "$(ROOT)" -s check V=1\n'
        self.assertEqual(wiring.make_calls(recipe), {"lint", "check"})

    def test_blocking_targets_are_parsed_from_help_comments(self) -> None:
        self.assertEqual(wiring.blocking_targets(MAKEFILE), ["check", "lint", "test", "gate"])


class DocStagesTest(WiringTestCase):
    """(e) The doc stages run in the docs-only list; test-doc-checks runs the doc test module."""

    def test_doc_stages_in_both_lists_pass(self) -> None:
        self.add_doc_stages()
        self.assertEqual(wiring.check_doc_stages_wired(self.root), [])

    def test_doc_stage_missing_from_docs_only_list_fails_by_name_then_passes(self) -> None:
        """On 2026-09-24, the gate skipped test_doc_checks_repo for docs-only PRs."""
        self.add_doc_stages(docs_only="doc-facts-check doc-refs-check")
        self.assertEqual(
            wiring.check_doc_stages_wired(self.root),
            ["doc stage 'test-doc-checks' is not in the docs-only stage list of scripts/gate.sh"],
        )
        self.add_doc_stages()
        self.assertEqual(wiring.check_doc_stages_wired(self.root), [])

    def test_doc_stage_that_is_not_a_blocking_target_fails_by_name(self) -> None:
        self.add_doc_stages()
        (self.root / "Makefile").write_text(
            (MAKEFILE + DOC_TARGETS).replace(
                "doc-refs-check: ## Blocking gate", "doc-refs-check: ## Advisory"
            )
        )
        self.assertEqual(
            wiring.check_doc_stages_wired(self.root),
            ["doc stage 'doc-refs-check' is not a Blocking-gate target in the Makefile"],
        )

    def test_doc_test_target_that_skips_the_repo_module_fails(self) -> None:
        self.add_doc_stages()
        (self.root / "Makefile").write_text(
            (MAKEFILE + DOC_TARGETS).replace(
                "unittest test_doc_checks_repo", "unittest discover -s tests/tooling"
            )
        )
        self.assertEqual(
            wiring.check_doc_stages_wired(self.root),
            ["Makefile `test-doc-checks` recipe does not run test_doc_checks_repo"],
        )

    def test_gate_script_without_docs_only_list_fails_closed(self) -> None:
        (self.root / "Makefile").write_text(MAKEFILE + DOC_TARGETS)
        self.assertEqual(
            wiring.check_doc_stages_wired(self.root),
            ['scripts/gate.sh has no indented docs-only stages="..." list'],
        )


class CliTest(WiringTestCase):
    """The verdict is the exit code: 0 clean, 1 on a problem, 2 outside a repo root."""

    def test_cli_exit_codes(self) -> None:
        self.add_doc_stages()
        original = (wiring.KNOWN_BATS_FILES, wiring.KNOWN_TOOLING_MODULES)
        wiring.KNOWN_BATS_FILES, wiring.KNOWN_TOOLING_MODULES = KNOWN_BATS, KNOWN_TOOLING
        self.addCleanup(self._restore_known, original)
        code, out, _ = self.capture(wiring.main, ["--root", str(self.root)])
        self.assertEqual(code, 0)
        self.assertIn("check_gate_wiring: ok", out)
        (self.root / "scripts" / "orphan.py").write_text("")
        code, _, err = self.capture(wiring.main, ["--root", str(self.root)])
        self.assertEqual(code, 1)
        self.assertIn("FAIL orphan script", err)
        code, _, _ = self.capture(wiring.main, ["--root", str(self.root / "nowhere")])
        self.assertEqual(code, 2)

    @staticmethod
    def _restore_known(original: tuple[frozenset[str], frozenset[str]]) -> None:
        wiring.KNOWN_BATS_FILES, wiring.KNOWN_TOOLING_MODULES = original


class RealRepoTest(unittest.TestCase):
    """The checks pass on this repository itself."""

    def test_real_repo_is_fully_wired(self) -> None:
        self.assertEqual(wiring.run_all(Path(REPO_ROOT), sys.executable), [])


if __name__ == "__main__":
    unittest.main()
