#!/usr/bin/env python3
"""Offline contract tests for scripts/30-gateway.sh's provider parser."""

import json
import subprocess
import unittest
from pathlib import Path

PARSER = Path(__file__).resolve().parents[1] / "config/catalog.jq"


def parse(provider, *models):
    result = subprocess.run(
        ["jq", "-r", "--arg", "provider", provider, "-f", str(PARSER)],
        input=json.dumps({"data": models}), text=True, capture_output=True, check=True,
    )
    return [line.split("\x1f") for line in result.stdout.splitlines()]


class CatalogTest(unittest.TestCase):
    def test_opencode_chat_protocol_and_metadata(self):
        chat = {
            "id": "test-flash", "type": "chat",
            "api": {"chat-completions": {}, "messages": {}},
            "modalities": {"input": ["text", "image/png"], "output": ["text"]},
            "limit": {"context": 200000, "input": 160000, "output": 32000},
            "capabilities": {"tools": {"supported": True}, "reasoning": {"supported": True}},
            "cost": {"text": {"input": {"price": .15, "cache": {"read": .003, "write": 0}},
                              "output": {"price": .6}}},
        }
        for provider in ["opencode-go", "opencode-zen"]:
            row, = parse(provider, chat,
                         {"id": "metadata-missing"},
                         {"id": "embed", "type": "embedding", "api": {"embeddings": {}}},
                         {"id": "image", "type": "image", "api": chat["api"]},
                         {"id": "native-only", "type": "chat", "api": {"responses": {}}})
            self.assertEqual(row[0], chat["id"])
            self.assertEqual(list(map(float, row[1:7])), [1.5e-7, 6e-7, 160000, 32000, 3e-9, 0])
            self.assertEqual(row[7:], ["true", "true", "true", ""])

    def test_openrouter_batch_and_output_filter(self):
        row, = parse(
            "openrouter",
            {"id": "vendor/a:batch", "endpoints": ["/api/v1/batches"]},
            {"id": "no-text", "architecture": {"input_modalities": ["audio"]}},
            {"id": "decisions", "architecture": {"output_modalities": ["decisions"]}},
            {"id": "~vendor/a", "endpoints": ["/api/v1/chat/completions"],
             "architecture": {"input_modalities": ["text", "image"], "output_modalities": ["text"]},
             "context_length": 100000, "top_provider": {"max_completion_tokens": 8192},
             "supported_parameters": ["reasoning"], "pricing": {"prompt": "-1", "completion": "0"}},
        )
        self.assertEqual(row, ["~vendor/a", "", "0", "100000", "8192", "", "",
                               "true", "true", "false", ""])

    def test_other_provider_metadata_and_cache_rates(self):
        row, = parse("synthetic", {
            "id": "hf:vendor/model", "context_length": 524288, "max_output_length": 65536,
            "supported_features": ["reasoning", "tools"], "input_modalities": ["text", "image"],
            "pricing": {"prompt": "$0.0000001", "completion": "$0.000003",
                        "input_cache_reads": "$0.00000003", "input_cache_writes": "$0.0000005"},
        })
        self.assertEqual(list(map(float, row[1:7])), [1e-7, 3e-6, 524288, 65536, 3e-8, 5e-7])
        self.assertEqual(row[7:], ["true", "true", "true", ""])
        self.assertIn(".", row[1])  # PyYAML interprets 1e-07 without a dot as a string.
        row, = parse("neuralwatt", {
            "id": "small", "metadata": {
                "pricing": {"input_per_million": .45, "cached_input_per_million": .25},
                "limits": {"max_context_length": 200000, "max_output_tokens": 50000},
                "capabilities": {"tools": False, "vision": True, "reasoning": True},
            },
        })
        self.assertAlmostEqual(float(row[1]), 4.5e-7, places=15)
        self.assertEqual(float(row[5]), 2.5e-7)
        self.assertEqual(row[3:5], ["200000", "50000"])
        self.assertEqual(row[7:], ["true", "true", "false", ""])
        row, = parse("deepseek", {"id": "flash", "context_window": 1000000,
                                  "max_output_tokens": 300000, "input_modalities": ["text", "image"],
                                  "effort": {"supported_levels": ["low", "high"]}})
        self.assertEqual(row[3:], ["1000000", "300000", "", "", "true", "true", "", '["low","high"]'])

    def test_efforts_are_explicit_stable_and_safe_for_yaml(self):
        values = ["max", "low", "none", "low", None, "other\n  injected: true"]
        for provider, fields in [
            ("opencode-go", {"capabilities": {"reasoning": {"effort": values}}}),
            ("opencode-zen", {"capabilities": {"reasoning": {"effort": values}}}),
            ("openrouter", {"reasoning": {"supported_efforts": values}}),
            ("neuralwatt", {"metadata": {"reasoning": {"supported_efforts": values,
                                                      "accepted_efforts": ["xhigh"]}}}),
            ("synthetic", {"reasoning_parameters": {"efforts": values}}),
        ]:
            with self.subTest(provider=provider):
                row, = parse(provider, {"id": "m", "api": {"chat-completions": {}}, **fields})
                self.assertEqual(row[8:], ["true", "", '["none","low","max"]'])
        for caps in [{"effort": "high"}, {"effort": ["unknown"]},
                     {"effort": ["high"], "supported": False}]:
            row, = parse("opencode-go", {"id": "m", "api": {"chat-completions": {}},
                                         "capabilities": {"reasoning": caps}})
            self.assertEqual(row[-1], "")

    def test_unknowns_stable_order_and_input_validation(self):
        rows = parse("ollama", {"id": "vendor/b"}, {"id": "a:30b"})
        self.assertEqual([row[0] for row in rows], ["a:30b", "vendor/b"])
        self.assertEqual(rows[0][1:], [""] * 6 + ["false", "false", "", ""])
        row, = parse("ollama", {"id": "bad-limits", "context_length": "10\nother: 3",
                                "max_output_tokens": 1.5,
                                "pricing": {"prompt": "NaN", "completion": "1e999"}})
        self.assertEqual(row[1:7], [""] * 6)
        for bad in ["*", "vendor/*", "", "abc\x1f42", 'a"\nnew: key', "id\\test", None]:
            with self.assertRaises(subprocess.CalledProcessError):
                parse("ollama", {"id": bad})
        with self.assertRaises(subprocess.CalledProcessError):
            parse("ollama", {"id": "same"}, {"id": "same"})


if __name__ == "__main__":
    unittest.main()
