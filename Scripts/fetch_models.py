import argparse, hashlib, json, pathlib, shutil, urllib.request as net

cli = argparse.ArgumentParser(description="Fetch pinned Ghostwriter models")
cli.add_argument("--include-gemma", action="store_true", help="Also fetch the optional Debug model")
options = cli.parse_args()

P = pathlib.Path
root = "https://huggingface.co"

for key, repo, base in [
    ("qwen", "ss-lab/Qwen3-0.6B-Base-GGUF", "Qwen3-0.6B-Base"),
    ("gemma", "Jessylg27/gemma-4-E2B-GGUF", "gemma-4-E2B"),
]:
    if key == "gemma" and not options.include_gemma:
        continue
    lock = P(f"Config/{key}.lock.json")
    name = base + "-Q4_K_M.gguf"
    if lock.exists():
        spec = json.loads(lock.read_text())
    else:
        url = f"{root}/api/models/{repo}?blobs=true"
        with net.urlopen(url, timeout=60) as r:
            info = json.load(r)
        item = next(x for x in info["siblings"] if x["rfilename"] == name)
        spec = dict(
            repo=repo,
            file=name,
            revision=info["sha"],
            sha256=item["lfs"]["sha256"],
        )
    if (spec["repo"], spec["file"]) != (repo, name):
        raise ValueError("unexpected model source")
    dest = P(f".local/models/{key}.gguf")
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest if dest.exists() else dest.with_suffix(".part")
    if tmp != dest:
        url = f"{root}/{repo}/resolve/{spec['revision']}/{name}"
        print(f"Downloading {key} from {url} ...", flush=True)
        with net.urlopen(url, timeout=600) as r, tmp.open("wb") as f:
            shutil.copyfileobj(r, f)
    print(f"Verifying SHA-256 for {key} ({tmp}) ...", flush=True)
    with tmp.open("rb") as f:
        digest = hashlib.file_digest(f, "sha256").hexdigest()
        if digest != spec["sha256"]:
            raise ValueError(f"unverified file {tmp}: expected {spec['sha256']}, got {digest}")
    if tmp != dest:
        tmp.replace(dest)
    if not lock.exists():
        lock.parent.mkdir(parents=True, exist_ok=True)
        lock.write_text(json.dumps(spec, indent=2, sort_keys=True) + "\n")
    print(f"Verified {key}: {spec['sha256']}", flush=True)
