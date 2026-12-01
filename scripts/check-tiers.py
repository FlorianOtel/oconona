#!/usr/bin/env python3
"""
check-tiers.py — verify tier → model assignment consistency across the oconona project.

config/orchestra-tiers.yaml holds a `profiles:` map (default, anthropic). Each profile
has `tiers:` and `recommendations:`. The legacy flat layout (top-level `tiers:` /
`recommendations:`) is still accepted and treated as the `default` profile.

Hard-fail checks (exit 1 if ANY fail), per profile:
  1. [default only] Agent frontmatter models match the profile's tier definitions.
     agents/*.md is not edited per profile (Option A: runtime `model:` override), so
     the anthropic profile is not compared against frontmatter.
  2. All tier and recommendation models exist in model-rates.yaml.
  3. All tier and recommendation models exist in context-windows.yaml.
  4. [default only] All tier and recommendation models exist in the OpenCode provider
     config (opencode.json). For other profiles this is a soft warning.

Soft-warn checks (print warnings, continue, exit 0 regardless; default profile only):
  1. README.md tier-model table mentions each tier model.
  2. AGENTS.md model-recommendations block mentions each recommendation model.
  3. commands/brain.md mentions Reviewer model in first 20 lines.
  4. docs/design.md mentions each tier model somewhere.

Lookup keys:
  - model-rates.yaml: provider-qualified (e.g. "amazon-bedrock-eu/eu.anthropic.claude-sonnet-5-5").
  - context-windows.yaml: provider prefix stripped for anthropic/ and amazon-bedrock-eu/
    (bare model keys, as ctx-segment.sh receives them); sohoai/ keeps its prefix.
  - opencode.json: provider block is read from `providers` (current OC shape) or
    `provider` (legacy shape); the model key is the part after the first "/".

Usage:
  python check-tiers.py [--repo-root /path/to/repo] [--opencode-json PATH] [--profile NAME]

Note: opencode.json is soft-warned (not hard-failed) when absent or unparseable.
      --opencode-json PATH overrides the default location (~/.config/opencode/opencode.json).
      --profile NAME checks only that profile (default: all profiles in the file).
"""

import json
import yaml
import sys
import re
from pathlib import Path
from argparse import ArgumentParser


# Provider prefixes stripped before the context-windows.yaml lookup (bare model keys).
CTX_STRIPPED_PREFIXES = ("anthropic/", "amazon-bedrock-eu/")


def load_yaml(filepath):
    """Load YAML file, return dict or die with [HARD-FAIL]."""
    try:
        with open(filepath) as f:
            return yaml.safe_load(f)
    except FileNotFoundError:
        print(f"[HARD-FAIL] {filepath}: file not found")
        sys.exit(1)
    except Exception as e:
        print(f"[HARD-FAIL] {filepath}: {e}")
        sys.exit(1)


def extract_yaml_frontmatter(filepath):
    """Extract YAML frontmatter (between top --- delimiters) from a markdown file.

    Falls back to simple key-value parsing if YAML parsing fails
    (e.g., due to unquoted special characters in description).
    """
    try:
        with open(filepath) as f:
            content = f.read()
    except FileNotFoundError:
        return None

    if not content.startswith("---"):
        return None

    # Find closing ---
    lines = content.split('\n')
    if len(lines) < 2 or lines[0] != "---":
        return None

    for i in range(1, len(lines)):
        if lines[i].strip() == "---":
            fm_text = "\n".join(lines[1:i])
            try:
                return yaml.safe_load(fm_text)
            except Exception as e:
                # Fallback: simple key-value parsing for common fields
                result = {}
                for line in fm_text.split('\n'):
                    if ':' in line and not line.startswith(' '):
                        key, val = line.split(':', 1)
                        result[key.strip()] = val.strip()
                return result if result else None
    return None


def ctx_lookup_key(model):
    """Map a provider-qualified model ID to its context-windows.yaml key."""
    for prefix in CTX_STRIPPED_PREFIXES:
        if model.startswith(prefix):
            return model[len(prefix):]
    # SoHoAI models use full prefix in context-windows
    return model


def section_models(section, profile_name, section_name, hard_fails):
    """Return {key: model} for a tiers/recommendations section, hard-failing on malformed entries."""
    out = {}
    for key, entry in (section or {}).items():
        if not isinstance(entry, dict) or "model" not in entry:
            hard_fails.append(f"[{profile_name}] {section_name}.{key}: missing 'model' field")
            continue
        out[key] = entry["model"]
    return out


def main():
    parser = ArgumentParser(description="Verify tier → model assignment consistency")
    parser.add_argument("--repo-root", help="Repository root (default: inferred from script location)")
    parser.add_argument("--opencode-json", help="Path to opencode.json (default: ~/.config/opencode/opencode.json)")
    parser.add_argument("--profile", help="Check only this profile (default: every profile in orchestra-tiers.yaml)")
    args = parser.parse_args()

    if args.repo_root:
        repo_root = Path(args.repo_root).resolve()
    else:
        repo_root = Path(__file__).parent.parent

    # Track results
    hard_fails = []
    soft_warns = []

    # Load tiers config
    tiers_file = repo_root / "config" / "orchestra-tiers.yaml"
    if not tiers_file.exists():
        print("[HARD-FAIL] config/orchestra-tiers.yaml: file not found")
        sys.exit(1)

    tiers_config = load_yaml(tiers_file) or {}
    if "profiles" in tiers_config:
        profiles = tiers_config.get("profiles") or {}
        if not isinstance(profiles, dict) or not profiles:
            print("[HARD-FAIL] config/orchestra-tiers.yaml: 'profiles' must be a non-empty map")
            sys.exit(1)
    else:
        # Legacy flat layout: top-level tiers/recommendations == the default profile.
        profiles = {"default": {"tiers": tiers_config.get("tiers", {}),
                                "recommendations": tiers_config.get("recommendations", {})}}

    if args.profile:
        if args.profile not in profiles:
            print(f"[HARD-FAIL] --profile {args.profile!r}: not defined in config/orchestra-tiers.yaml "
                  f"(known: {', '.join(profiles)})")
            sys.exit(1)
        selected = [args.profile]
    else:
        selected = list(profiles.keys())

    # Load rates / context-window / OC provider data once.
    rates_file = repo_root / "scripts" / "model-rates.yaml"
    rates_config = load_yaml(rates_file) or {}
    provider_models = set(rates_config.get("provider_models", {}).keys())

    ctx_file = repo_root / "config" / "context-windows.yaml"
    ctx_config = load_yaml(ctx_file) or {}
    ctx_models = set(ctx_config.get("models", {}).keys())

    oc_json_path = (
        Path(args.opencode_json) if args.opencode_json
        else Path.home() / ".config" / "opencode" / "opencode.json"
    )
    oc_providers = None
    if not oc_json_path.exists():
        soft_warns.append(
            f"opencode.json: not found at {oc_json_path} — skipping OC-availability check"
        )
    else:
        oc_config = None
        try:
            with open(oc_json_path) as f:
                oc_config = json.load(f)
        except Exception as e:
            soft_warns.append(
                f"opencode.json: could not parse {oc_json_path}: {e} — skipping OC-availability check"
            )
        if oc_config is not None:
            # Current OC shape is `providers`; legacy shape is `provider`.
            oc_providers = {**(oc_config.get("providers") or {}), **(oc_config.get("provider") or {})}

    default_tier_models = {}
    default_rec_models = {}

    for pname in selected:
        pdef = profiles[pname] or {}
        print(f"\n== profile: {pname} ==")
        tier_models = section_models(pdef.get("tiers"), pname, "tiers", hard_fails)
        rec_models = section_models(pdef.get("recommendations"), pname, "recommendations", hard_fails)
        all_models = set(tier_models.values()) | set(rec_models.values())
        is_default = pname == "default"
        if is_default:
            default_tier_models, default_rec_models = tier_models, rec_models

        # ────── HARD-FAIL CHECKS ──────────────────────────────────────────────────

        # Check 1: Agent frontmatter models match tier definitions (default profile only)
        if is_default:
            for tier_name, expected_model in tier_models.items():
                agent_file = repo_root / "agents" / f"{tier_name}.md"
                if not agent_file.exists():
                    hard_fails.append(f"agents/{tier_name}.md: file not found")
                    continue

                fm = extract_yaml_frontmatter(agent_file)
                if not fm or "model" not in fm:
                    hard_fails.append(f"agents/{tier_name}.md: no 'model' field in frontmatter")
                    continue

                actual_model = fm["model"]
                if actual_model != expected_model:
                    hard_fails.append(
                        f"agents/{tier_name}.md: model is {actual_model}, expected {expected_model}"
                    )
                else:
                    print(f"[OK] agents/{tier_name}.md model matches tiers.{tier_name}")

        # Check 2: All models exist in model-rates.yaml
        for model in sorted(all_models):
            if model not in provider_models:
                hard_fails.append(f"[{pname}] model-rates.yaml: no entry for {model}")
            else:
                print(f"[OK] model-rates.yaml: {model} entry exists")

        # Check 3: All models exist in context-windows.yaml
        for model in sorted(all_models):
            lookup_key = ctx_lookup_key(model)
            if lookup_key not in ctx_models:
                hard_fails.append(f"[{pname}] context-windows.yaml: no entry for {model} (key {lookup_key!r})")
            else:
                print(f"[OK] context-windows.yaml: {model} entry exists")

        # Check 4: All models exist in OpenCode's provider config — i.e. models OC
        # can actually dispatch. Hard-fail for default; soft-warn for other profiles.
        if oc_providers is not None:
            for model in sorted(all_models):
                if "/" not in model:
                    hard_fails.append(
                        f"[{pname}] opencode.json: malformed model ID {model!r} (expected 'provider/key')"
                    )
                    continue
                provider_name, bare_key = model.split("/", 1)
                provider_block = oc_providers.get(provider_name)
                if provider_block is None:
                    msg = f"opencode.json: provider '{provider_name}' not found (from {model})"
                    if is_default:
                        hard_fails.append(f"[{pname}] {msg}")
                    else:
                        soft_warns.append(f"[{pname}] {msg}")
                    continue
                if bare_key not in (provider_block.get("models") or {}):
                    msg = (f"opencode.json: no entry for {model} "
                           f"(provider.{provider_name}.models.{bare_key} missing)")
                    if is_default:
                        hard_fails.append(f"[{pname}] {msg}")
                    else:
                        soft_warns.append(f"[{pname}] {msg}")
                else:
                    print(f"[OK] opencode.json: {model} entry exists")

    # ────── SOFT-WARN CHECKS (default profile tier/recommendation models) ─────────

    if "default" in selected:
        # Check 1: README.md mentions tier models in model-tiers table (lines 5-15)
        readme_file = repo_root / "README.md"
        if readme_file.exists():
            try:
                with open(readme_file) as f:
                    all_lines = f.readlines()
                    readme_lines = all_lines[4:15] if len(all_lines) >= 5 else []
                readme_text = "".join(readme_lines)
                for model in default_tier_models.values():
                    if model not in readme_text:
                        soft_warns.append(f"README.md: tier-table may not reflect {model}")
                    else:
                        print(f"[OK] README.md: {model} appears in tier-table")
            except Exception as e:
                soft_warns.append(f"README.md: could not read (error: {e})")
        else:
            soft_warns.append("README.md: file not found")

        # Check 2: AGENTS.md mentions each model in "model recommendations" block
        agents_md_file = repo_root / "AGENTS.md"
        if agents_md_file.exists():
            try:
                with open(agents_md_file) as f:
                    agents_text = f.read()
                # Look for the "## Brain and /duo model recommendations" header
                if "## Brain and /duo model recommendations" in agents_text or \
                   "## Brain" in agents_text or "model recommendations" in agents_text:
                    # Extract text after this header
                    idx = max(agents_text.find("## Brain"), agents_text.find("## model"))
                    rec_block = agents_text[idx:] if idx >= 0 else agents_text
                    for model in default_rec_models.values():
                        if model not in rec_block:
                            soft_warns.append(f"AGENTS.md: model-recommendations block may not reflect {model}")
                        else:
                            print(f"[OK] AGENTS.md: {model} appears in model-recommendations")
                else:
                    soft_warns.append("AGENTS.md: 'model recommendations' block not found")
            except Exception as e:
                soft_warns.append(f"AGENTS.md: could not read (error: {e})")
        else:
            soft_warns.append("AGENTS.md: file not found")

        # Check 3: commands/brain.md mentions Reviewer model in first 20 lines
        brain_cmd_file = repo_root / "commands" / "brain.md"
        reviewer_model = default_tier_models.get("reviewer", "anthropic/claude-sonnet-5-5")
        researcher_model = "anthropic/claude-haiku-5-5"
        if brain_cmd_file.exists():
            try:
                with open(brain_cmd_file) as f:
                    brain_lines = f.readlines()[:20]
                brain_text = "".join(brain_lines)
                if reviewer_model not in brain_text:
                    soft_warns.append(f"commands/brain.md: Reviewer model mention may be stale")
                else:
                    print(f"[OK] commands/brain.md: Reviewer model ({reviewer_model}) mentioned")
                if researcher_model not in brain_text:
                    soft_warns.append(f"commands/brain.md: Researcher model mention may be stale ({researcher_model} not in first 20 lines)")
                else:
                    print(f"[OK] commands/brain.md: Researcher model ({researcher_model}) mentioned")
            except Exception as e:
                soft_warns.append(f"commands/brain.md: could not read (error: {e})")
        else:
            soft_warns.append("commands/brain.md: file not found")

        # Check 4: docs/design.md mentions each tier model
        design_file = repo_root / "docs" / "design.md"
        if design_file.exists():
            try:
                with open(design_file) as f:
                    design_text = f.read()
                for model in default_tier_models.values():
                    if model not in design_text:
                        soft_warns.append(f"docs/design.md: tier table may not reflect {model}")
                    else:
                        print(f"[OK] docs/design.md: {model} appears in design doc")
            except Exception as e:
                soft_warns.append(f"docs/design.md: could not read (error: {e})")
        else:
            soft_warns.append("docs/design.md: file not found")

    # ────── PRINT RESULTS ──────────────────────────────────────────────────────────

    print()
    for warn in soft_warns:
        print(f"[SOFT-WARN] {warn}")

    print(f"check-tiers: {len(hard_fails)} hard-fail(s), {len(soft_warns)} soft-warn(s)")

    if hard_fails:
        print("\nHard failures:")
        for fail in hard_fails:
            print(f"  [HARD-FAIL] {fail}")
        sys.exit(1)

    sys.exit(0)


if __name__ == "__main__":
    main()
