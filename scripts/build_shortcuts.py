#!/usr/bin/env python3
"""Writes the ready-made shortcuts that take a question from FeedMine to an assistant.

    python3 scripts/build_shortcuts.py            # feedmine/Resources/*.shortcut, signed so that anyone can add them

Three steps each: FeedMine asks the question and adds the reader's stories, the assistant answers, the answer is shown.
"""
import plistlib
import subprocess
import sys
import tempfile
import uuid
from pathlib import Path

DESTINATION = Path(__file__).resolve().parent.parent / "feedmine/Resources"
FEEDMINE = {"TeamIdentifier": "955573A4YH", "BundleIdentifier": "com.feedmine.app", "Name": "FeedMine",
            "AppIntentIdentifier": "PrepareQuestionIntent"}
# The name is what the reader says to Siri, so it is the same in every language.
ASSISTANTS = {
    "FeedMine Claude": ("message", "Ask Claude", {
        "TeamIdentifier": "Q6L2SF6YDW", "BundleIdentifier": "com.anthropic.claude", "Name": "Claude",
        "AppIntentIdentifier": "ClaudeAppIntentsExtension"}),
    "FeedMine ChatGPT": ("prompt", "Ask ChatGPT", {
        "TeamIdentifier": "2DC432GLL2", "BundleIdentifier": "com.openai.chat", "Name": "ChatGPT",
        "AppIntentIdentifier": "AskIntent"}),
}


def output_of(step: str, name: str) -> dict:
    return {"Value": {"string": "\ufffc", "attachmentsByRange": {
        "{0, 1}": {"Type": "ActionOutput", "OutputUUID": step, "OutputName": name}}},
        "WFSerializationType": "WFTextTokenString"}


def app_action(descriptor: dict, step: str, **parameters) -> dict:
    return {"WFWorkflowActionIdentifier": f"{descriptor['BundleIdentifier']}.{descriptor['AppIntentIdentifier']}",
            "WFWorkflowActionParameters": {"UUID": step, "AppIntentDescriptor": descriptor, **parameters}}


def workflow(name: str) -> dict:
    parameter, output, descriptor = ASSISTANTS[name]
    question, answer = (str(uuid.uuid5(uuid.NAMESPACE_URL, f"feedmine/{name}/{step}")).upper() for step in "12")
    return {
        "WFWorkflowClientVersion": "3612.0.2.1",
        "WFWorkflowMinimumClientVersion": 900, "WFWorkflowMinimumClientVersionString": "900",
        "WFWorkflowIcon": {"WFWorkflowIconStartColor": 4282601983, "WFWorkflowIconGlyphNumber": 59511},
        "WFWorkflowTypes": [], "WFWorkflowInputContentItemClasses": [], "WFWorkflowOutputContentItemClasses": [],
        "WFWorkflowImportQuestions": [], "WFWorkflowHasOutputFallback": False,
        "WFWorkflowActions": [
            app_action(FEEDMINE, question),
            app_action(descriptor, answer, **{parameter: output_of(question, "Prepare a question for an assistant")}),
            {"WFWorkflowActionIdentifier": "is.workflow.actions.showresult",
             "WFWorkflowActionParameters": {"Text": output_of(answer, output)}},
        ],
    }


def main() -> int:
    for name in ASSISTANTS:
        with tempfile.TemporaryDirectory() as folder:
            unsigned = Path(folder) / f"{name}.shortcut"
            unsigned.write_bytes(plistlib.dumps(workflow(name), fmt=plistlib.FMT_BINARY))
            signed = Path(folder) / f"{name} signed.shortcut"
            subprocess.run(["shortcuts", "sign", "--mode", "anyone", "--input", str(unsigned), "--output", str(signed)],
                           check=True)
            # The bytes, not the file: what the signer writes in the repository was seen to go away by itself.
            (DESTINATION / f"{name}.shortcut").write_bytes(signed.read_bytes())
            print(name, signed.stat().st_size)
    return 0


if __name__ == "__main__":
    sys.exit(main())
