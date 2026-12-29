import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile
import unittest


REPO_ROOT = Path(__file__).resolve().parents[1]


class PiProviderTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="pi-provider-test-")
        self.addCleanup(self.tmp.cleanup)
        self.home = Path(self.tmp.name) / "home"
        self.home.mkdir()
        self.config = Path(self.tmp.name) / "chezmoi.toml"
        self.config.touch()
        self.source = Path(self.tmp.name) / "source"
        agent = self.source / "private_dot_pi/private_agent"
        agent.mkdir(parents=True)
        for name in ("private_models.json.tmpl", "modify_settings.json"):
            shutil.copyfile(REPO_ROOT / "private_dot_pi/private_agent" / name, agent / name)
        shutil.copyfile(REPO_ROOT / ".chezmoiignore", self.source / ".chezmoiignore")
        # .chezmoiignore lists the skills from .chezmoidata.
        shutil.copytree(REPO_ROOT / ".chezmoidata", self.source / ".chezmoidata")
        self.env = {
            **os.environ,
            "HOME": str(self.home),
            "USERPROFILE": str(self.home),
        }

    def chezmoi(self, *args, data):
        result = subprocess.run(
            [
                os.environ.get("CHEZMOI", "chezmoi"),
                "--config", str(self.config),
                "--source", str(self.source),
                "--destination", str(self.home),
                "--override-data", json.dumps(data),
                *map(str, args),
            ],
            env=self.env,
            capture_output=True,
            text=True,
            timeout=20,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def render(self, name, data):
        return json.loads(self.chezmoi("cat", self.home / ".pi/agent" / name, data=data))

    def test_gateway_defaults_discovery_and_compaction(self):
        data = {"llmProxyBaseUrl": "http://proxy.test:1"}
        providers = self.render("models.json", data)["providers"]
        settings = self.render("settings.json", data)
        self.assertEqual(settings["defaultProvider"], "amd-openai-dvue")
        self.assertEqual(settings["defaultModel"], "GPT-6.2-Sol")
        self.assertEqual(settings["defaultThinkingLevel"], "high")
        overrides = settings["compaction"]["modelOverrides"]
        for name in ("amd-openai", "amd-openai-dvue", "amd-openai-pdue"):
            provider = providers[name]
            pattern = provider["modelIdRegex"]
            self.assertEqual(provider["modelApi"][pattern], "openai-responses")
            for model in ("gpt-5.6-sol", "gpt-6-sol", "gpt-6.1-sol", "GPT-6.1-Terra",
                          "GPT-6.2-Astra", "GPT-6.2-Sol", "gpt-6.3-astra"):
                self.assertRegex(model, pattern)
                self.assertEqual(overrides[f"{name}/{model}"]["reserveTokens"], 1050000 - 272000)
            for model in ("gpt-5.5", "GPT-60-Sol", "gpt-5x6-sol", "Claude-Sonnet-5-5"):
                self.assertNotRegex(model, pattern)
        data.update(piDefaultProvider="amd-gemini", piDefaultModel="gemini-4-neon")
        custom = self.render("settings.json", data)
        self.assertEqual(custom["defaultProvider"], "amd-gemini")
        self.assertEqual(custom["defaultModel"], "gemini-4-neon")

    def test_neon_and_carbon_are_selectable_through_both_gateway_protocols(self):
        data = {"llmProxyBaseUrl": "http://proxy.test:1/"}
        providers = self.render("models.json", data)["providers"]
        scope = self.render("settings.json", data)["enabledModels"]
        routes = (
            ("amd-gemini", "google-generative-ai", "Antigravity/v1beta"),
            ("amd-gemini-unified", "openai-completions", "Unified/v1"),
        )
        for name, api, route in routes:
            with self.subTest(provider=name):
                provider = providers[name]
                self.assertEqual(provider["api"], api)
                self.assertEqual(provider["baseUrl"], f"http://proxy.test:1/amd-llm-api/{route}")
                self.assertEqual(provider["apiKey"], "dummy")
                models = {model["id"]: model for model in provider.get("models", [])}
                for model_id in ("gemini-4-neon", "gemini-4-carbon"):
                    self.assertIn(model_id, models)
                    self.assertIs(models[model_id]["reasoning"], True)
                carbon = models["gemini-4-carbon"]
                self.assertEqual(carbon["input"], ["text", "image"])
                self.assertEqual(carbon["thinkingLevelMap"], {
                    "off": None, "minimal": None, "low": "low", "medium": "medium",
                    "high": "high", "xhigh": None, "max": None,
                })
                self.assertIn(f"{name}/*", scope)
        unified = providers["amd-gemini-unified"]
        self.assertIs(unified["discoverModels"], True)
        self.assertRegex("gemini-4-neon", unified["modelIdRegex"])
        self.assertRegex("gemini-4-carbon", unified["modelIdRegex"])
        self.assertNotRegex("GPT-6.2-Sol", unified["modelIdRegex"])

    def test_missing_or_blank_key_omits_deepseek(self):
        for key in (None, "", " \t "):
            with self.subTest(key=key):
                data = {} if key is None else {"deepseekApiKey": key}
                managed = self.chezmoi("managed", "--include=files", data=data)
                self.assertNotIn(".pi/agent/models.json", managed.splitlines())
                data["llmProxyBaseUrl"] = "http://proxy.test:1/"
                providers = self.render("models.json", data)["providers"]
                self.assertEqual(len(providers), 6)
                self.assertNotIn("deepseek", providers)
                settings = self.render("settings.json", data)
                self.assertNotIn("deepseek/*", settings["enabledModels"])

    def test_key_adds_official_provider_with_or_without_gateway(self):
        key = 'test-"key\\with-backslash'
        for proxy in (None, "http://proxy.test:1/"):
            with self.subTest(proxy=proxy):
                data = {"deepseekApiKey": key}
                if proxy:
                    data["llmProxyBaseUrl"] = proxy
                providers = self.render("models.json", data)["providers"]
                self.assertEqual(providers["deepseek"], {
                    "baseUrl": "https://api.deepseek.com",
                    "api": "openai-completions",
                    "apiKey": key,
                })
                self.assertEqual(len(providers), 7 if proxy else 1)
                settings = self.render("settings.json", data)
                expected_scope = ["deepseek/*"]
                if proxy:
                    expected_scope = [
                        "amd-anthropic/*", "amd-openai/*",
                        "amd-openai-dvue/*", "amd-openai-pdue/*",
                        "amd-gemini/*", "amd-gemini-unified/*",
                        *expected_scope,
                    ]
                self.assertEqual(settings["enabledModels"], expected_scope)

    @unittest.skipIf(os.name == "nt", "POSIX file permissions")
    def test_rendered_credentials_are_owner_only(self):
        path = self.home / ".pi/agent/models.json"
        path.parent.mkdir(parents=True, mode=0o700)
        self.chezmoi(
            "apply", "--exclude=scripts,externals", path,
            data={"deepseekApiKey": "test-key"},
        )
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)


if __name__ == "__main__":
    unittest.main()
