"""Объединяет результаты Allure и рассчитывает покрытие по отчётам JaCoCo каждого модуля."""

from collections import Counter
import json
import os
from pathlib import Path
import shutil
import sys
import xml.etree.ElementTree as ET


MODULES = ("gateway", "switch", "authorization", "card-management")
SUITES = tuple(f"java-{module}" for module in MODULES) + ("e2e",)
CATEGORIES = [
    {"name": "Infrastructure", "matchedStatuses": ["broken", "failed"],
     "traceRegex": "(?s).*(ConnectException|UnknownHostException|ContainerLaunchException).*"},
    {"name": "Test setup or data", "matchedStatuses": ["broken", "failed"],
     "messageRegex": "(?s).*(\\[TEST\\]|Unexpected fixture).*"},
    {"name": "Confirmed product defect", "matchedStatuses": ["failed"], "messageRegex": "(?s).*\\[PRODUCT\\].*"},
    {"name": "Assertion failure to investigate", "matchedStatuses": ["failed"]},
    {"name": "Execution error to investigate", "matchedStatuses": ["broken"]},
]


def write_json(path, value):
    path.write_text(json.dumps(value, indent=2) + "\n")


def prepare(artifacts, output, history):
    destination = output / "allure-results"
    destination.mkdir(parents=True)
    missing = []
    summary = ["### Allure", "", "| Suite | Passed | Failed | Broken | Skipped |", "|---|---:|---:|---:|---:|"]
    for suite in SUITES:
        source = artifacts / f"allure-results-{suite}"
        results = sorted(source.glob("*-result.json"))
        if not results:
            missing.append(f"Allure: {suite}")
            summary.append(f"| {suite} | Missing | | | |")
            continue
        counts = Counter(json.loads(result.read_text())["status"] for result in results)
        summary.append(f"| {suite} | {counts['passed']} | {counts['failed']} | {counts['broken']} | {counts['skipped']} |")
        for file in source.iterdir():
            if file.is_file():
                if (destination / file.name).exists():
                    raise RuntimeError(f"Duplicate Allure result or attachment: {file.name}")
                shutil.copyfile(file, destination / file.name)

    write_json(destination / "categories.json", CATEGORIES)
    if history.is_dir():
        shutil.copytree(history, destination / "history")
    run_id = os.getenv("GITHUB_RUN_ID")
    run_number = int(os.getenv("GITHUB_RUN_NUMBER", "1"))
    run_url = f'{os.getenv("GITHUB_SERVER_URL")}/{os.getenv("GITHUB_REPOSITORY")}/actions/runs/{run_id}' if run_id else ""
    write_json(destination / "executor.json", {
        "name": "GitHub Actions" if run_id else "Local verification",
        "type": "github" if run_id else "local",
        "buildOrder": run_number,
        "buildName": f"Run #{run_number}",
        "reportName": f"Practice 8 · run #{run_number}",
        **({"buildUrl": run_url} if run_url else {}),
    })
    (destination / "environment.properties").write_text(f'ref={os.getenv("GITHUB_REF_NAME", "local")}\n')

    summary += ["", "### JaCoCo branch coverage", "", "| Module | Covered | Missed | Coverage |", "|---|---:|---:|---:|"]
    coverage = {}
    for module in MODULES:
        path = artifacts / f"jacoco-report-{module}" / "jacoco.xml"
        if not path.is_file():
            missing.append(f"JaCoCo: {module}")
            summary.append(f"| {module} | Missing | | |")
            continue
        counter = ET.parse(path).find("./counter[@type='BRANCH']")
        if counter is None:
            missing.append(f"JaCoCo branch counter: {module}")
            summary.append(f"| {module} | Missing branch counter | | |")
            continue
        covered, missed = int(counter.get("covered")), int(counter.get("missed"))
        total = covered + missed
        rate = covered * 100 / total if total else None
        value = f"{rate:.2f}%" if rate is not None else "N/A"
        summary.append(f"| {module} | {covered} | {missed} | {value} |")
        coverage[module] = {"covered": covered, "missed": missed, "branch_percent": rate}

    write_json(output / "coverage.json", {
        "run_id": run_id, "run_number": run_number, "sha": os.getenv("GITHUB_SHA"), "modules": coverage,
    })
    (output / "missing.txt").write_text("".join(f"{line}\n" for line in missing))
    summary_path = output / "checks.md"
    summary_path.write_text("\n".join(summary) + "\n")
    if len(SUITES) == sum(line.startswith("Allure:") for line in missing):
        raise SystemExit("No Allure test results were collected")


if __name__ == "__main__":
    prepare(*(Path(value) for value in sys.argv[1:]))
