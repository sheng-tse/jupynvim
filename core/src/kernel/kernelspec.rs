// Discover Jupyter kernels by scanning kernelspec directories.
// Reference: https://jupyter-client.readthedocs.io/en/stable/kernels.html

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::ffi::{OsStr, OsString};
use std::path::PathBuf;

/// Why a kernelspec cannot start: the interpreter it runs (`path`, its
/// argv[0], or for a bare name the name) and what is wrong with it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Broken {
    pub path: String,
    /// `missing` (not there, or a link to something that is not), `not on PATH`
    /// (a bare name no executable of which is on the kernel's PATH) or
    /// `not executable`
    pub reason: String,
}

const MISSING: &str = "missing";
const NOT_ON_PATH: &str = "not on PATH";
const NOT_EXECUTABLE: &str = "not executable";

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct KernelSpec {
    /// Kernel name (directory name under kernels/)
    pub name: String,
    /// Path to the kernel directory containing kernel.json
    pub path: PathBuf,
    /// Argv to launch the kernel (with {connection_file} placeholder)
    pub argv: Vec<String>,
    pub display_name: String,
    pub language: String,
    #[serde(default)]
    pub interrupt_mode: Option<String>,
    #[serde(default)]
    pub env: HashMap<String, String>,
    #[serde(default)]
    pub metadata: serde_json::Value,
    /// Set by discovery for a spec whose interpreter cannot be found; such a
    /// spec is never chosen by default and a start that names it fails with
    /// one line (`start_error`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub broken: Option<Broken>,
}

#[derive(Debug, Deserialize)]
struct KernelJson {
    argv: Vec<String>,
    display_name: String,
    language: String,
    #[serde(default)]
    interrupt_mode: Option<String>,
    #[serde(default)]
    env: HashMap<String, String>,
    #[serde(default)]
    metadata: serde_json::Value,
}

// Tests: the kernel dirs and conda prefixes discovery reads in place of the
// host's, on the thread that set them (with_test_host), so a test sees the
// machine it describes and not the one it runs on.
#[cfg(test)]
thread_local! {
    static TEST_HOST: std::cell::RefCell<Option<(Vec<PathBuf>, Vec<PathBuf>)>> = const { std::cell::RefCell::new(None) };
}

/// Runs `f` with discovery reading `kernel_dirs` (kernelspec dirs, each
/// holding `<name>/kernel.json`) and `conda` (env prefixes) on this thread,
/// and nothing of the host's.
#[cfg(test)]
pub(crate) fn with_test_host<T>(kernel_dirs: Vec<PathBuf>, conda: Vec<PathBuf>, f: impl FnOnce() -> T) -> T {
    struct Reset;
    impl Drop for Reset {
        fn drop(&mut self) {
            TEST_HOST.with(|t| *t.borrow_mut() = None);
        }
    }
    TEST_HOST.with(|t| *t.borrow_mut() = Some((kernel_dirs, conda)));
    let _reset = Reset;
    f()
}

#[cfg(test)]
fn test_host() -> Option<(Vec<PathBuf>, Vec<PathBuf>)> {
    TEST_HOST.with(|t| t.borrow().clone())
}

/// Standard Jupyter kernelspec dirs in priority order.
fn search_dirs() -> Vec<PathBuf> {
    #[cfg(test)]
    if let Some((dirs, _)) = test_host() {
        return dirs;
    }
    let mut dirs = Vec::new();
    if let Ok(s) = std::env::var("JUPYTER_PATH") {
        for p in s.split(':') {
            dirs.push(PathBuf::from(p).join("kernels"));
        }
    }
    if let Some(home) = dirs::home_dir() {
        // macOS user data
        dirs.push(home.join("Library/Jupyter/kernels"));
        // Linux user data
        if let Some(data) = dirs::data_dir() {
            dirs.push(data.join("jupyter/kernels"));
        }
        // Conda env shadow
        if let Ok(prefix) = std::env::var("CONDA_PREFIX") {
            dirs.push(PathBuf::from(&prefix).join("share/jupyter/kernels"));
        }
        if let Ok(prefix) = std::env::var("VIRTUAL_ENV") {
            dirs.push(PathBuf::from(&prefix).join("share/jupyter/kernels"));
        }
    }
    // System
    dirs.push(PathBuf::from("/usr/share/jupyter/kernels"));
    dirs.push(PathBuf::from("/usr/local/share/jupyter/kernels"));
    dirs.push(PathBuf::from("/opt/homebrew/share/jupyter/kernels"));
    dirs
}

/// All conda environment prefixes on this machine, whatever flavor of conda:
/// - `~/.conda/environments.txt`: conda's own registry, maintained for every
///   install kind. This is what makes `module load anaconda3` setups work:
///   the system install lives at an arbitrary module path, but user envs are
///   created under `~/.conda/envs` and BOTH end up registered here.
/// - Conventional home roots (miniconda3/anaconda3/...) + their `envs/*`,
///   plus `~/.conda/envs/*`, as fallback when environments.txt is absent.
/// - `CONDA_PREFIX` / `CONDA_EXE` from the backend env, when present.
/// Existing dirs only, deduped, registry order first.
fn conda_prefixes_from(home: Option<PathBuf>) -> Vec<PathBuf> {
    let mut out: Vec<PathBuf> = Vec::new();
    let mut seen: std::collections::HashSet<PathBuf> = std::collections::HashSet::new();
    let add = |p: PathBuf, out: &mut Vec<PathBuf>, seen: &mut std::collections::HashSet<PathBuf>| {
        if p.is_dir() && seen.insert(p.clone()) {
            out.push(p);
        }
    };
    if let Some(home) = home {
        if let Ok(txt) = std::fs::read_to_string(home.join(".conda/environments.txt")) {
            for line in txt.lines() {
                let line = line.trim();
                if !line.is_empty() {
                    add(PathBuf::from(line), &mut out, &mut seen);
                }
            }
        }
        for root in ["miniconda3", "anaconda3", "miniforge3", "mambaforge", "micromamba"] {
            let r = home.join(root);
            add(r.clone(), &mut out, &mut seen);
            if let Ok(envs) = std::fs::read_dir(r.join("envs")) {
                for e in envs.flatten() {
                    add(e.path(), &mut out, &mut seen);
                }
            }
        }
        if let Ok(envs) = std::fs::read_dir(home.join(".conda/envs")) {
            for e in envs.flatten() {
                add(e.path(), &mut out, &mut seen);
            }
        }
    }
    out
}

/// conda_prefixes_from + prefixes implied by the backend's own environment:
/// CONDA_PREFIX / CONDA_EXE, and conda/python found on PATH. The PATH scan is
/// what makes `module load anaconda3` work: modules typically ONLY prepend
/// PATH (no CONDA_* vars), and a system install is never in the user's
/// ~/.conda/environments.txt unless they've created envs with it.
/// Kept separate from conda_prefixes_from so tests stay hermetic.
fn conda_prefixes() -> Vec<PathBuf> {
    #[cfg(test)]
    if let Some((_, conda)) = test_host() {
        return conda;
    }
    let mut out = conda_prefixes_from(dirs::home_dir());
    let mut seen: std::collections::HashSet<PathBuf> = out.iter().cloned().collect();
    fn add(p: PathBuf, out: &mut Vec<PathBuf>, seen: &mut std::collections::HashSet<PathBuf>) {
        if p.is_dir() && seen.insert(p.clone()) {
            out.push(p);
        }
    }
    fn add_root(root: PathBuf, out: &mut Vec<PathBuf>, seen: &mut std::collections::HashSet<PathBuf>) {
        if let Ok(envs) = std::fs::read_dir(root.join("envs")) {
            for e in envs.flatten() {
                add(e.path(), out, seen);
            }
        }
        add(root, out, seen);
    }
    if let Ok(p) = std::env::var("CONDA_PREFIX") {
        add(PathBuf::from(p), &mut out, &mut seen);
    }
    if let Ok(exe) = std::env::var("CONDA_EXE") {
        // .../<root>/bin/conda -> <root>, plus its envs
        if let Some(root) = PathBuf::from(exe).parent().and_then(|b| b.parent()).map(|r| r.to_path_buf()) {
            add_root(root, &mut out, &mut seen);
        }
    }
    // PATH scan: any bin dir holding `conda` or a python whose prefix ships
    // jupyter kernels is an env/install worth listing.
    if let Ok(path) = std::env::var("PATH") {
        for dir in std::env::split_paths(&path) {
            let prefix = match dir.parent() {
                Some(p) => p.to_path_buf(),
                None => continue,
            };
            if dir.join("conda").is_file() {
                add_root(prefix.clone(), &mut out, &mut seen);
            } else if (dir.join("python3").is_file() || dir.join("python").is_file())
                && prefix.join("share/jupyter/kernels").is_dir()
            {
                add(prefix, &mut out, &mut seen);
            }
        }
    }
    out
}

/// Is `prefix` one of Pixi's environments, `<project>/.pixi/envs/<name>`?
fn is_pixi_env(prefix: &std::path::Path) -> bool {
    let named = |p: Option<&std::path::Path>, want: &str| {
        p.and_then(|p| p.file_name()).map_or(false, |n| n == want)
    };
    let envs = prefix.parent();
    named(envs, "envs") && named(envs.and_then(|p| p.parent()), ".pixi")
}

/// Human label for an env prefix: its basename, with the parent folded in
/// when the basename alone is ambiguous:
///   /opt/packages/anaconda3/2024.10 -> "anaconda3-2024.10" (version dir)
///   /home/me/myproj/.venv           -> "myproj-.venv" (generic venv name)
///   /home/me/myproj/.pixi/envs/default -> "myproj-pixi" (Pixi's default env;
///     another Pixi env keeps its name: "myproj-pixi-dev")
fn env_label(prefix: &std::path::Path) -> String {
    let base = prefix
        .file_name()
        .map(|s| s.to_string_lossy().into_owned())
        .unwrap_or_else(|| "env".to_string());
    if is_pixi_env(prefix) {
        // the dir that holds `.pixi`: <project>/.pixi/envs/<name>
        let project = prefix
            .parent()
            .and_then(|p| p.parent())
            .and_then(|p| p.parent())
            .and_then(|p| p.file_name())
            .map(|s| s.to_string_lossy().into_owned());
        let pixi = match project {
            Some(project) => format!("{project}-pixi"),
            None => "pixi".to_string(),
        };
        return if base == "default" { pixi } else { format!("{pixi}-{base}") };
    }
    let generic_venv = base == ".venv" || base == "venv" || base == "env";
    let version_like = base.chars().next().map_or(false, |c| c.is_ascii_digit());
    if generic_venv || version_like {
        if let Some(parent) = prefix.parent().and_then(|p| p.file_name()) {
            let parent = parent.to_string_lossy();
            // envs/<name> and .conda/<name> are user-chosen env names, not
            // version dirs; keep just the name there.
            if parent != "envs" && parent != ".conda" {
                return format!("{parent}-{base}");
            }
        }
    }
    base
}

/// Project-local env prefixes: walk up from `start_dir` (10 levels) looking
/// for `.venv` / `venv` / `env` dirs and, after them in each dir, Pixi's
/// default env (`.pixi/envs/default`). Closest-first, so the first entry is
/// the one auto-venv should prefer. Only dirs that actually contain kernels
/// get used downstream (pip's ipykernel ships
/// `<venv>/share/jupyter/kernels/python3`, so no manual registration needed;
/// Pixi's conda packages ship the same).
pub fn project_env_prefixes(start_dir: &std::path::Path) -> Vec<PathBuf> {
    let mut out = Vec::new();
    let mut dir = start_dir.to_path_buf();
    for _ in 0..10 {
        for name in [".venv", "venv", "env"] {
            let p = dir.join(name);
            if p.is_dir() {
                out.push(p);
            }
        }
        let pixi = dir.join(".pixi/envs/default");
        if pixi.is_dir() {
            out.push(pixi);
        }
        match dir.parent() {
            Some(parent) => dir = parent.to_path_buf(),
            None => break,
        }
    }
    out
}

/// The closest project env's python kernel for `start_dir`, if any, whose
/// interpreter can be found. Used by
/// auto-venv on the backend (remote parity with the frontend's local `.venv`
/// detection): a notebook inside a project with its own env runs on that env
/// unless the user explicitly picked a kernel.
///
/// A venv without ipykernel is still taken (it is offered with an ipykernel
/// install, see `synthesize_env_kernel`). A Pixi env is not: nothing is
/// installed into it, so the walk ends at a Pixi python that has no python
/// kernel (None, the notebook's own kernel is used), the same way the
/// frontend's walk ends there. A `.pixi/envs/default` dir with no python in it
/// is passed over.
pub fn closest_project_python_kernel(start_dir: &std::path::Path) -> Option<KernelSpec> {
    for prefix in project_env_prefixes(start_dir) {
        let mut found: HashMap<String, KernelSpec> = HashMap::new();
        add_conda_kernels(&mut found, std::slice::from_ref(&prefix));
        // an env whose interpreter cannot be found (a venv whose base python
        // was removed) is passed over, and the walk goes on
        if let Some(spec) = found
            .into_values()
            .find(|s| s.language.eq_ignore_ascii_case("python") && interpreter_problem(s).is_none())
        {
            return Some(spec);
        }
        if is_pixi_env(&prefix) && ["bin/python", "bin/python3"].iter().any(|c| prefix.join(c).is_file()) {
            return None;
        }
    }
    None
}

/// Unique (key, display label) for an env kernel. Plain `base` when free,
/// else `base-<label>`; when two envs share a label (two "project" envs in
/// different roots), the nearest meaningful ancestor dir is folded in
/// ("shared-project"), with a numeric suffix as last resort. Without this the
/// second same-named env was silently dropped from the picker.
fn disambiguated(
    found: &HashMap<String, KernelSpec>,
    base: &str,
    prefix: &std::path::Path,
    label: &str,
    qualify: bool,
) -> (String, String) {
    if !qualify && !found.contains_key(base) {
        return (base.to_string(), label.to_string());
    }
    let mut lab = label.to_string();
    let mut key = format!("{base}-{lab}");
    if found.contains_key(&key) {
        let mut anc = prefix.parent();
        while let Some(a) = anc {
            if let Some(name) = a.file_name().map(|s| s.to_string_lossy().into_owned()) {
                if name != "envs" && name != ".conda" {
                    lab = format!("{name}-{label}");
                    key = format!("{base}-{lab}");
                    break;
                }
            }
            anc = a.parent();
        }
    }
    let mut n = 2;
    while found.contains_key(&key) {
        lab = format!("{label}-{n}");
        key = format!("{base}-{lab}");
        n += 1;
    }
    (key, lab)
}

/// Add per-conda-env kernels (VSCode style: every env with ipykernel shows up,
/// no manual `ipykernel install` registration needed, since conda's ipykernel ships
/// `<prefix>/share/jupyter/kernels/python3`). Registered kernels found in the
/// standard dirs keep priority; name collisions get namespaced `<name>-<env>`.
/// Relative `python`/`python3` argv is rewritten to the env's own binary so
/// the kernel spawns correctly even when the backend's PATH lacks the env
/// (the `module load anaconda3` case). A Pixi env without a python kernel is
/// not offered with an ipykernel install (nothing is pip-installed into an
/// env Pixi manages): it is left out.
fn add_conda_kernels(found: &mut HashMap<String, KernelSpec>, prefixes: &[PathBuf]) {
    add_env_kernels(found, prefixes, false);
}

/// add_conda_kernels for the project-local envs of a notebook (`project`):
/// each kernel is named `<name>-<label>` even when `<name>` is free and is
/// marked as a project env's (is_project_env). A project env's Python is the
/// auto-venv's (closest_project_python_kernel) or the one named exactly (a
/// picker's choice saved in the notebook): it never answers to the plain
/// `python3` every notebook names, nor to a name's or a language's fallback
/// (choose_default), so a start with auto_venv off or with a kernel picked
/// never runs it otherwise.
fn add_project_kernels(found: &mut HashMap<String, KernelSpec>, prefixes: &[PathBuf]) {
    add_env_kernels(found, prefixes, true);
}

/// Marks `spec` as a kernel of a notebook's project-local env.
fn mark_project_env(spec: &mut KernelSpec) {
    if !spec.metadata.is_object() {
        spec.metadata = serde_json::json!({});
    }
    if let Some(m) = spec.metadata.as_object_mut() {
        let j = m.entry("jupynvim").or_insert_with(|| serde_json::json!({}));
        if !j.is_object() {
            *j = serde_json::json!({});
        }
        if let Some(j) = j.as_object_mut() {
            j.insert("project_env".into(), serde_json::Value::Bool(true));
        }
    }
}

/// Whether discovery found `spec` in a notebook's project-local env.
pub fn is_project_env(spec: &KernelSpec) -> bool {
    spec.metadata.pointer("/jupynvim/project_env").and_then(|v| v.as_bool()) == Some(true)
}

fn add_env_kernels(found: &mut HashMap<String, KernelSpec>, prefixes: &[PathBuf], project: bool) {
    // Dedupe against already-found kernels by resolved interpreter path, so a
    // registered spec and its conda twin don't both show.
    let mut known_argv0: std::collections::HashSet<String> =
        found.values().filter_map(|s| s.argv.first().cloned()).collect();
    for prefix in prefixes {
        let kdir = prefix.join("share/jupyter/kernels");
        let entries = match std::fs::read_dir(&kdir) {
            Ok(e) => e,
            Err(_) => {
                // No registered kernels in this env (no ipykernel installed).
                // Still list it if it has a python: picking it triggers an
                // automatic `pip install ipykernel` into the env at start
                // (VSCode-style), so every env is selectable with zero setup.
                // Not a Pixi env, which has its packages managed by Pixi.
                if !is_pixi_env(prefix) {
                    synthesize_env_kernel(found, prefix, &mut known_argv0, project);
                }
                continue;
            }
        };
        let label = env_label(prefix);
        let mut added_python = false;
        for ent in entries.flatten() {
            let path = ent.path();
            if !path.is_dir() {
                continue;
            }
            let base = match path.file_name().and_then(|s| s.to_str()) {
                Some(s) => s.to_string(),
                None => continue,
            };
            let mut spec = match load_one(&base, &path) {
                Ok(s) => s,
                Err(_) => continue,
            };
            if let Some(a0) = spec.argv.first().cloned() {
                if a0 == "python" || a0 == "python3" {
                    // A link counts when its target is gone: that env is then
                    // broken, instead of running whatever python PATH has.
                    for cand in ["bin/python", "bin/python3"] {
                        let py = prefix.join(cand);
                        if is_file_or_link(&py) {
                            spec.argv[0] = py.to_string_lossy().into_owned();
                            break;
                        }
                    }
                }
            }
            if let Some(a0) = spec.argv.first() {
                if known_argv0.contains(a0) {
                    continue; // same interpreter already listed
                }
            }
            let (key, lab) = disambiguated(found, &base, prefix, &label, project);
            if !spec.display_name.contains(&lab) {
                spec.display_name = format!("{} ({})", spec.display_name, lab);
            }
            if spec.language.eq_ignore_ascii_case("python") {
                added_python = true;
            }
            spec.name = key.clone();
            if let Some(a0) = spec.argv.first() {
                known_argv0.insert(a0.clone());
            }
            if project {
                mark_project_env(&mut spec);
            }
            found.insert(key, spec);
        }
        // kernels dir existed but yielded no python kernel (e.g. only an R
        // kernel registered): still offer the env's python via auto-install
        // (except a Pixi env, as above).
        if !added_python && !is_pixi_env(prefix) {
            synthesize_env_kernel(found, prefix, &mut known_argv0, project);
        }
    }
}

/// A file, or a link (also one whose target is gone): something that is
/// there to be run or found broken.
fn is_file_or_link(p: &std::path::Path) -> bool {
    std::fs::symlink_metadata(p).map_or(false, |m| m.is_file() || m.file_type().is_symlink())
}

/// Offer an env's python as a pickable kernel even though ipykernel isn't
/// installed there. argv is the real launch command; metadata flags the env
/// prefix so start_kernel can `pip install ipykernel` into it first.
fn synthesize_env_kernel(
    found: &mut HashMap<String, KernelSpec>,
    prefix: &std::path::Path,
    known_argv0: &mut std::collections::HashSet<String>,
    project: bool,
) {
    let py = ["bin/python", "bin/python3"]
        .iter()
        .map(|c| prefix.join(c))
        .find(|p| is_file_or_link(p));
    let py = match py {
        Some(p) => p.to_string_lossy().into_owned(),
        None => return, // not a python env
    };
    if known_argv0.contains(&py) {
        return;
    }
    let label = env_label(prefix);
    let (key, lab) = disambiguated(found, "python3", prefix, &label, project);
    known_argv0.insert(py.clone());
    let mut spec = KernelSpec {
        name: key.clone(),
        path: prefix.to_path_buf(),
        argv: vec![
            py,
            "-m".to_string(),
            "ipykernel_launcher".to_string(),
            "-f".to_string(),
            "{connection_file}".to_string(),
        ],
        display_name: format!("Python ({lab}) [installs ipykernel]"),
        language: "python".to_string(),
        interrupt_mode: None,
        env: HashMap::new(),
        metadata: serde_json::json!({
            "jupynvim": { "ensure_ipykernel": true, "prefix": prefix.to_string_lossy() }
        }),
        broken: None,
    };
    if project {
        mark_project_env(&mut spec);
    }
    found.insert(key, spec);
}

pub fn discover_all() -> Vec<KernelSpec> {
    discover_for_dir(None)
}

/// Full kernel discovery, each spec marked `broken` when its interpreter
/// cannot be found. With `dir` set (a notebook's directory), kernels
/// from project-local envs (`.venv`/`venv`/`env` and Pixi's default env
/// `.pixi/envs/default`, walking up) are included ahead of conda envs, so the
/// kernel picker can offer them directly.
pub fn discover_for_dir(dir: Option<&std::path::Path>) -> Vec<KernelSpec> {
    let mut found: HashMap<String, KernelSpec> = HashMap::new();
    for sdir in search_dirs() {
        let entries = match std::fs::read_dir(&sdir) {
            Ok(e) => e,
            Err(_) => continue,
        };
        for ent in entries.flatten() {
            let path = ent.path();
            if !path.is_dir() {
                continue;
            }
            let name = match path.file_name().and_then(|s| s.to_str()) {
                Some(s) => s.to_string(),
                None => continue,
            };
            // First-found-wins (search dirs are ordered by priority)
            if found.contains_key(&name) {
                continue;
            }
            if let Ok(spec) = load_one(&name, &path) {
                found.insert(name, spec);
            }
        }
    }
    // Project-local envs first (closest wins naming), then conda envs
    // (miniconda, anaconda, module-loaded system installs).
    if let Some(d) = dir {
        add_project_kernels(&mut found, &project_env_prefixes(d));
    }
    add_conda_kernels(&mut found, &conda_prefixes());
    let mut list: Vec<KernelSpec> = found.into_values().collect();
    // Which specs cannot start: a few stats each (a bare name is looked up on
    // its PATH once per name), on the machine that runs the kernel.
    let backend_path = std::env::var_os("PATH");
    let mut memo = PathMemo::new();
    for spec in &mut list {
        spec.broken = problem(spec, backend_path.as_deref(), &mut memo);
    }
    list.sort_by(|a, b| a.display_name.cmp(&b.display_name));
    list
}

pub fn discover_by_name(name: &str) -> Option<KernelSpec> {
    discover_all().into_iter().find(|s| s.name == name)
}

/// A kernelspec found by name, or what became of it.
#[derive(Debug)]
pub enum Choice {
    /// The spec to start. `replaced` is the notebook's own spec (its name and
    /// why it cannot start) when that exact name exists but is broken and
    /// another spec was taken instead.
    Found { spec: KernelSpec, replaced: Option<(String, Broken)> },
    /// Specs matched `name` or its language, and every one is broken (each
    /// listed once, the best match first).
    NoneWorking { name: String, broken: Vec<(String, Broken)> },
    /// Nothing matched.
    NoMatch,
}

/// Resolve a kernelspec name with sensible fallbacks, never taking a broken
/// spec.
///
/// Match priority:
///   1. Exact name match (`julia-1.12` → `julia-1.12`).
///   2. Prefix-with-dash match (`julia` → `julia-1.12` if installed).
///      Catches notebooks saved without a version suffix.
///   3. Language match (notebook says language="julia" but no exact / prefix
///      kernel found → use the first installed kernel whose language matches).
///      Lets a notebook from a 1.10 user open cleanly on a machine with only
///      1.12 installed, even if name and prefix both differ.
/// Each step takes the first spec that is not broken (its interpreter can be
/// found). An exact match that is broken is passed over for the later steps
/// and reported as `replaced` with the spec that took its place; when only
/// broken specs matched, that is `NoneWorking`. A project env's Python
/// (is_project_env) is taken by its exact name alone: steps 2 and 3 pass it
/// over, so neither `python3` nor the language `python` reaches it (the
/// auto-venv takes it when that is on, before any of this).
pub fn choose_default(all: &[KernelSpec], name: &str, language: Option<&str>) -> Choice {
    fn note(seen: &mut Vec<(String, Broken)>, s: &KernelSpec) {
        if let Some(b) = &s.broken {
            if !seen.iter().any(|(n, _)| *n == s.name) {
                seen.push((s.name.clone(), b.clone()));
            }
        }
    }
    let mut seen: Vec<(String, Broken)> = Vec::new();
    let mut replaced = None;
    if let Some(s) = all.iter().find(|s| s.name == name) {
        match &s.broken {
            None => return Choice::Found { spec: s.clone(), replaced: None },
            Some(b) => {
                replaced = Some((s.name.clone(), b.clone()));
                note(&mut seen, s);
            }
        }
    }
    let fallback = |s: &&KernelSpec| !(is_project_env(s) && s.language.eq_ignore_ascii_case("python"));
    let prefix = format!("{name}-");
    for s in all.iter().filter(|s| s.name.starts_with(&prefix)).filter(fallback) {
        if s.broken.is_none() {
            return Choice::Found { spec: s.clone(), replaced };
        }
        note(&mut seen, s);
    }
    if let Some(lang) = language {
        let lang = lang.to_lowercase();
        for s in all.iter().filter(|s| s.language.to_lowercase() == lang).filter(fallback) {
            if s.broken.is_none() {
                return Choice::Found { spec: s.clone(), replaced };
            }
            note(&mut seen, s);
        }
    }
    if seen.is_empty() {
        Choice::NoMatch
    } else {
        Choice::NoneWorking { name: name.to_string(), broken: seen }
    }
}

// ---- interpreters that cannot be found ----

/// What the user reads of a path or a name: one line, whatever it holds.
fn one_line(s: &str) -> String {
    s.replace(['\n', '\r'], " ")
}

/// `kernel '<name>' cannot start: <path> is <reason>` (a bare name: `<name>
/// was not found on PATH`): the error of a start that names a spec whose
/// interpreter cannot be found. One line, for the user to read as it is.
pub fn start_error(name: &str, b: &Broken) -> anyhow::Error {
    let why = if b.reason == NOT_ON_PATH {
        format!("{} was not found on PATH", one_line(&b.path))
    } else {
        format!("{} is {}", one_line(&b.path), b.reason)
    };
    anyhow::anyhow!("kernel '{}' cannot start: {why}", one_line(name))
}

/// The error of a default start that matched only broken specs: `no working
/// kernel for '<name>': '<n>' <path> is <reason>[; ...]`.
pub fn no_working_error(name: &str, broken: &[(String, Broken)]) -> anyhow::Error {
    let each: Vec<String> = broken
        .iter()
        .map(|(n, b)| format!("'{}' {} is {}", one_line(n), one_line(&b.path), b.reason))
        .collect();
    anyhow::anyhow!("no working kernel for '{}': {}", one_line(name), each.join("; "))
}

/// Whether `e` says that the path is not there (and not that it may not be
/// looked at).
fn is_gone(e: &std::io::Error) -> bool {
    e.kind() == std::io::ErrorKind::NotFound
        || matches!(e.raw_os_error(), Some(c) if c == libc::ENOTDIR || c == libc::ELOOP)
}

/// Whether this process may execute `path`: what execvp asks.
fn can_execute(path: &std::path::Path) -> bool {
    use std::os::unix::ffi::OsStrExt;
    let Ok(c) = std::ffi::CString::new(path.as_os_str().as_bytes()) else { return false };
    // SAFETY: access only reads the NUL-terminated path it is given.
    unsafe { libc::access(c.as_ptr(), libc::X_OK) == 0 }
}

/// Whether an executable `name` is in a directory of `path`: Some(true) when
/// one is, Some(false) when none is, None when it cannot be told because an
/// entry is empty or relative (the kernel runs in the notebook's directory,
/// not here).
fn find_on_path(name: &str, path: &OsStr) -> Option<bool> {
    let mut open = false;
    for dir in std::env::split_paths(path) {
        if !dir.is_absolute() {
            open = true;
            continue;
        }
        let cand = dir.join(name);
        if std::fs::metadata(&cand).map_or(false, |m| m.is_file()) && can_execute(&cand) {
            return Some(true);
        }
    }
    if open { None } else { Some(false) }
}

/// The answers of `find_on_path` for one discovery, by (PATH, name).
type PathMemo = HashMap<(OsString, String), Option<bool>>;

fn broken(path: &str, reason: &str) -> Broken {
    Broken { path: path.to_string(), reason: reason.to_string() }
}

/// Whether `spec`'s interpreter cannot be found, the way the kernel's spawn
/// looks for it. argv[0] (`{resource_dir}` replaced, as the launch does):
///   - an absolute path that is not there, or a link to one that is not:
///     `missing`; one that is there but cannot be executed: `not executable`;
///   - a script whose `#!` line names an absolute interpreter that is not
///     there (`missing`, naming the interpreter), or `#!/usr/bin/env name`
///     with no executable `name` on the PATH (`not on PATH`, naming `name`),
///     when the line is one every kernel and `env` read the same way
///     (`script_problem` says which are not);
///   - a bare name with no executable of that name on the PATH of the spec's
///     `env` (else this backend's): `not on PATH`.
/// Anything this cannot judge (no argv, a path that is not absolute, a PATH
/// entry that is relative, a stat that fails for another reason than the
/// path not being there, a `#!` line that is long, holds a `#` or a control
/// byte, or has words `env` rewrites) is not broken: a spec is marked only
/// when its interpreter is known not to be found, so a working one never is,
/// and the spawn error is mapped (`spawn_error`) for what slips through.
pub fn interpreter_problem(spec: &KernelSpec) -> Option<Broken> {
    problem_in(spec, std::env::var_os("PATH").as_deref())
}

/// `interpreter_problem` with this backend's PATH given.
fn problem_in(spec: &KernelSpec, backend_path: Option<&OsStr>) -> Option<Broken> {
    problem(spec, backend_path, &mut PathMemo::new())
}

fn problem(spec: &KernelSpec, backend_path: Option<&OsStr>, memo: &mut PathMemo) -> Option<Broken> {
    let a0 = spec.argv.first()?.replace("{resource_dir}", spec.path.to_string_lossy().as_ref());
    if a0.is_empty() {
        return None;
    }
    // what the kernel's PATH is: its own env's, else this process's
    let path: Option<OsString> =
        spec.env.get("PATH").map(OsString::from).or_else(|| backend_path.map(OsStr::to_os_string));
    if a0.contains('/') {
        if !a0.starts_with('/') {
            return None; // resolved in the kernel's working directory
        }
        return absolute_problem(&a0, path.as_deref(), memo);
    }
    on_path_problem(&a0, path.as_deref(), memo)
}

/// A bare `name` that is on no executable on `path`.
fn on_path_problem(name: &str, path: Option<&OsStr>, memo: &mut PathMemo) -> Option<Broken> {
    let path = path?;
    let found = *memo
        .entry((path.to_os_string(), name.to_string()))
        .or_insert_with(|| find_on_path(name, path));
    (found == Some(false)).then(|| broken(name, NOT_ON_PATH))
}

fn absolute_problem(a0: &str, path: Option<&OsStr>, memo: &mut PathMemo) -> Option<Broken> {
    let p = std::path::Path::new(a0);
    let meta = match std::fs::metadata(p) {
        Ok(m) => m,
        Err(e) if is_gone(&e) => return Some(broken(a0, MISSING)),
        Err(_) => return None,
    };
    if !meta.is_file() || !can_execute(p) {
        return Some(broken(a0, NOT_EXECUTABLE));
    }
    script_problem(p, meta.len(), path, memo)
}

/// How many bytes of a script's first line are judged: the smallest `#!`
/// buffer of a kernel this runs on (Linux before 5.1 reads 128 bytes, Linux
/// from 5.1 on 256, macOS 512).
const SHEBANG_READ: u64 = 128;

/// A script (a small file starting `#!`) whose interpreter is not found.
/// A binary is never read: only a file of at most 4 KiB can be a launcher.
///
/// The `#!` line is judged only when every kernel this runs on and `env`
/// read it as this does, and anything else is not judged (None), so a
/// launcher that works is never marked and a start that fails keeps its
/// spawn error:
///   - the line ends within the first `SHEBANG_READ` bytes; a longer line is
///     cut by some kernels;
///   - the line holds no `#` (macOS ends the line there, Linux does not) and
///     no control byte other than a tab;
///   - words are split on a space or a tab only, so a path may hold any other
///     character (a no-break space, an ideographic space) and is named whole;
///   - the interpreter is an absolute path: gone is `missing`, naming it;
///   - for `env`, a word holding a quote, a backslash or a `$` is one that
///     `env -S` rewrites, and an assignment to `PATH` changes the lookup of
///     the program: neither is judged. The program, when it is a bare name
///     that is valid UTF-8, goes to the PATH check; when it is a path it is
///     `missing` if absolute and gone.
fn script_problem(p: &std::path::Path, len: u64, path: Option<&OsStr>, memo: &mut PathMemo) -> Option<Broken> {
    use std::io::Read;
    use std::os::unix::ffi::OsStrExt;
    if len == 0 || len > 4096 {
        return None;
    }
    let mut head = Vec::with_capacity(SHEBANG_READ as usize);
    std::fs::File::open(p).ok()?.take(SHEBANG_READ).read_to_end(&mut head).ok()?;
    let rest = head.strip_prefix(b"#!")?;
    let end = rest.iter().position(|b| *b == b'\n')?;
    let line = &rest[..end];
    if line.iter().any(|b| *b == b'#' || *b == 0x7f || (*b < 0x20 && *b != b'\t')) {
        return None;
    }
    let mut words = line.split(|b| *b == b' ' || *b == b'\t').filter(|w| !w.is_empty());
    let interp = words.next()?;
    if !interp.starts_with(b"/") {
        return None;
    }
    if let Err(e) = std::fs::metadata(OsStr::from_bytes(interp)) {
        return is_gone(&e).then(|| broken(&String::from_utf8_lossy(interp), MISSING));
    }
    if interp.rsplit(|b| *b == b'/').next() != Some(b"env".as_slice()) {
        return None;
    }
    // `#!/usr/bin/env [-S] [NAME=value]... program`: the program is looked up
    // on the PATH. Any other option of env is not modeled.
    let mut prog = None;
    for w in words {
        if w.iter().any(|b| matches!(b, b'"' | b'\'' | b'\\' | b'$')) {
            return None;
        }
        if w == b"-S" || w == b"--split-string" {
            continue;
        }
        if w.starts_with(b"-") {
            return None;
        }
        if let Some(eq) = w.iter().position(|b| *b == b'=') {
            if &w[..eq] == b"PATH" {
                return None;
            }
            continue;
        }
        prog = Some(w);
        break;
    }
    let prog = prog?;
    if prog.contains(&b'/') {
        return match std::fs::metadata(OsStr::from_bytes(prog)) {
            Err(e) if prog.starts_with(b"/") && is_gone(&e) => Some(broken(&String::from_utf8_lossy(prog), MISSING)),
            _ => None,
        };
    }
    on_path_problem(std::str::from_utf8(prog).ok()?, path, memo)
}

fn load_one(name: &str, dir: &PathBuf) -> Result<KernelSpec> {
    let kj_path = dir.join("kernel.json");
    let raw = std::fs::read_to_string(&kj_path)
        .with_context(|| format!("reading {}", kj_path.display()))?;
    let kj: KernelJson = serde_json::from_str(&raw)
        .with_context(|| format!("parsing {}", kj_path.display()))?;
    Ok(KernelSpec {
        name: name.to_string(),
        path: dir.clone(),
        argv: kj.argv,
        display_name: kj.display_name,
        language: kj.language,
        interrupt_mode: kj.interrupt_mode,
        env: kj.env,
        metadata: kj.metadata,
        broken: None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn discover_does_not_panic() {
        let _ = discover_all();
    }

    /// A file with the execute bits set, its directory made.
    fn mk_exec(path: &std::path::Path, body: &str) {
        use std::os::unix::fs::PermissionsExt;
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, body).unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
    }

    fn mk_env(prefix: &std::path::Path, display: &str) {
        let kdir = prefix.join("share/jupyter/kernels/python3");
        fs::create_dir_all(&kdir).unwrap();
        fs::create_dir_all(prefix.join("bin")).unwrap();
        mk_exec(&prefix.join("bin/python"), "");
        fs::write(
            kdir.join("kernel.json"),
            format!(
                r#"{{"argv":["python","-m","ipykernel_launcher","-f","{{connection_file}}"],"display_name":"{display}","language":"python"}}"#
            ),
        )
        .unwrap();
    }

    #[test]
    fn conda_envs_discovered_and_rewritten() {
        let home = std::env::temp_dir().join(format!("jvtest-conda-{}", std::process::id()));
        let _ = fs::remove_dir_all(&home);
        // module-anaconda-style: system base + user env under ~/.conda/envs,
        // both registered in environments.txt
        let base = home.join("opt/anaconda3/2024.10");
        let ml = home.join(".conda/envs/ml");
        mk_env(&base, "Python 3 (ipykernel)");
        mk_env(&ml, "Python 3 (ipykernel)");
        fs::create_dir_all(home.join(".conda")).unwrap();
        fs::write(
            home.join(".conda/environments.txt"),
            format!("{}\n{}\n", base.display(), ml.display()),
        )
        .unwrap();

        let prefixes = conda_prefixes_from(Some(home.clone()));
        assert!(prefixes.contains(&base), "base registered via environments.txt");
        assert!(prefixes.contains(&ml), "user env registered via environments.txt");

        let mut found: HashMap<String, KernelSpec> = HashMap::new();
        add_conda_kernels(&mut found, &prefixes);
        assert_eq!(found.len(), 2, "one kernel per env");
        // first env keeps the plain name; second is namespaced
        let plain = found.get("python3").expect("base keeps python3 name");
        assert_eq!(plain.argv[0], base.join("bin/python").to_string_lossy());
        let ns = found.get("python3-ml").expect("env namespaced as python3-ml");
        assert_eq!(ns.argv[0], ml.join("bin/python").to_string_lossy());
        assert!(ns.display_name.contains("(ml)"), "display labeled: {}", ns.display_name);
        // version-basename label folds in the parent dir name
        assert!(plain.display_name.contains("anaconda3-2024.10"), "label: {}", plain.display_name);

        // dedupe: a registered kernel with the same interpreter suppresses the twin
        let mut found2: HashMap<String, KernelSpec> = HashMap::new();
        found2.insert(
            "python3".into(),
            KernelSpec {
                name: "python3".into(),
                path: ml.clone(),
                argv: vec![ml.join("bin/python").to_string_lossy().into_owned(), "-m".into(), "ipykernel_launcher".into()],
                display_name: "Registered".into(),
                language: "python".into(),
                interrupt_mode: None,
                env: HashMap::new(),
                metadata: serde_json::Value::Null,
                broken: None,
            },
        );
        add_conda_kernels(&mut found2, &prefixes);
        assert_eq!(found2.len(), 2, "ml twin deduped by interpreter, base added");
        assert!(found2.contains_key("python3-anaconda3-2024.10") || found2.values().any(|s| s.argv[0] == base.join("bin/python").to_string_lossy()),
            "base env still added under a namespaced key");

        let _ = fs::remove_dir_all(&home);
    }

    #[test]
    fn same_named_envs_both_listed() {
        // Mirrors the PSC case: ~/.conda/envs/project AND
        // /ocean/.../shared/envs/project. The second must not be dropped.
        let root = std::env::temp_dir().join(format!("jvtest-coll-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let a = root.join("home/.conda/envs/project");
        let b = root.join("ocean/shared/envs/project");
        // a has ipykernel-style registered kernel; b has only a python (so it
        // goes through synthesize_env_kernel)
        mk_env(&a, "Python 3 (ipykernel)");
        fs::create_dir_all(b.join("bin")).unwrap();
        mk_exec(&b.join("bin/python"), "");

        let mut found: HashMap<String, KernelSpec> = HashMap::new();
        // a registered "python3" name is usually present already
        found.insert("python3".into(), KernelSpec {
            name: "python3".into(), path: root.clone(),
            argv: vec!["/usr/bin/python3".into()],
            display_name: "Python 3".into(), language: "python".into(),
            interrupt_mode: None, env: HashMap::new(), metadata: serde_json::Value::Null, broken: None,
        });
        add_conda_kernels(&mut found, &[a.clone(), b.clone()]);
        assert!(found.contains_key("python3-project"), "first project listed: {:?}", found.keys().collect::<Vec<_>>());
        let second = found.iter().find(|(k, _)| k.starts_with("python3-shared-project")
            || k.starts_with("python3-project-2"));
        assert!(second.is_some(), "second project disambiguated, not dropped: {:?}", found.keys().collect::<Vec<_>>());
        let (_, spec) = second.unwrap();
        assert!(spec.metadata.pointer("/jupynvim/ensure_ipykernel").is_some(),
            "ipykernel-less env flagged for auto-install");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn project_envs_walk_up_and_label() {
        let root = std::env::temp_dir().join(format!("jvtest-proj-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        // myproj/.venv (closest) and a parent-level env/
        let nb_dir = root.join("work/myproj/notebooks");
        fs::create_dir_all(&nb_dir).unwrap();
        let dotvenv = root.join("work/myproj/.venv");
        let envdir = root.join("work/env");
        mk_env(&dotvenv, "Python 3 (ipykernel)");
        mk_env(&envdir, "Python 3 (ipykernel)");

        let prefixes = project_env_prefixes(&nb_dir);
        assert_eq!(prefixes[0], dotvenv, "closest env first: {prefixes:?}");
        assert!(prefixes.contains(&envdir));

        // closest python kernel = the .venv, argv rewritten absolute
        let closest = closest_project_python_kernel(&nb_dir).expect("found project kernel");
        assert_eq!(closest.argv[0], dotvenv.join("bin/python").to_string_lossy());

        // labels fold the project dir in for generic venv names
        let mut found: HashMap<String, KernelSpec> = HashMap::new();
        add_conda_kernels(&mut found, &prefixes);
        assert!(found.values().any(|s| s.display_name.contains("(myproj-.venv)")),
            "labels: {:?}", found.values().map(|s| s.display_name.clone()).collect::<Vec<_>>());

        let _ = fs::remove_dir_all(&root);
    }

    /// A project env's kernels are named apart from the plain names every
    /// notebook uses and are marked, and a name or a language reaches a
    /// project env's Python only when it names it exactly; a kernel of
    /// another language in it is a kernel like any other. On a machine with
    /// nothing else (the test host is empty) and on one with a conda env.
    #[test]
    fn a_project_envs_python_is_taken_by_its_name_alone() {
        let root = std::env::temp_dir().join(format!("jvtest-projname-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let nb_dir = root.join("myproj/notebooks");
        fs::create_dir_all(&nb_dir).unwrap();
        // a venv with no ipykernel (offered with an install) and one holding a Julia kernel
        let bare = root.join("myproj/.venv");
        fs::create_dir_all(bare.join("bin")).unwrap();
        mk_exec(&bare.join("bin/python"), "");
        let jenv = root.join("myproj/notebooks/env");
        let julia = jenv.join("bin/julia");
        fs::create_dir_all(jenv.join("share/jupyter/kernels/ijulia")).unwrap();
        fs::create_dir_all(jenv.join("bin")).unwrap();
        mk_exec(&julia, "");
        fs::write(jenv.join("share/jupyter/kernels/ijulia/kernel.json"),
            serde_json::json!({ "argv": [julia.to_string_lossy(), "kernel.jl", "{connection_file}"],
                                "display_name": "Julia", "language": "julia" }).to_string()).unwrap();
        let conda = root.join("conda/envs/base");
        mk_env(&conda, "Python 3 (ipykernel)");
        for (host, prefixes, plain) in [("nothing else", vec![], None), ("a conda env", vec![conda.clone()], Some(conda.join("bin/python")))] {
            with_test_host(vec![], prefixes, || {
                let listed = discover_for_dir(Some(&nb_dir));
                let venv = listed.iter().find(|s| s.argv[0] == bare.join("bin/python").to_string_lossy())
                    .unwrap_or_else(|| panic!("{host}: the venv is listed: {listed:?}"));
                assert_eq!(venv.name, "python3-myproj-.venv", "{host}: named apart from python3");
                assert!(is_project_env(venv), "{host}: marked");
                let jk = listed.iter().find(|s| s.language == "julia").expect("the env's Julia kernel is listed");
                assert!(jk.name != "ijulia" && is_project_env(jk), "{host}: {}", jk.name);
                // python3 and the language python never reach the venv; its own name does
                for (name, language) in [("python3", Some("python")), ("python3", None), ("jvtest-nope", Some("python"))] {
                    match choose_default(&listed, name, language) {
                        Choice::Found { spec, .. } => {
                            assert_ne!(spec.argv[0], venv.argv[0], "{host}: {name} {language:?} took the project env");
                            assert_eq!(Some(PathBuf::from(&spec.argv[0])), plain, "{host}: {name} {language:?}");
                        }
                        other => assert!(plain.is_none(), "{host}: {name} {language:?} gave {other:?}"),
                    }
                }
                assert!(matches!(choose_default(&listed, &venv.name, Some("python")),
                    Choice::Found { ref spec, .. } if spec.argv[0] == venv.argv[0]), "{host}: the picker's name starts it");
                // the env's Julia kernel is a fallback by its language like any other
                assert!(matches!(choose_default(&listed, "julia", Some("julia")),
                    Choice::Found { ref spec, .. } if spec.language == "julia"), "{host}: the Julia kernel by language");
            });
        }
        let _ = fs::remove_dir_all(&root);
    }

    // ---- Pixi's default environment (.pixi/envs/default) ----

    /// A fresh temp root for one test (removed first, so a rerun starts clean).
    fn pixi_root(tag: &str) -> PathBuf {
        let root = std::env::temp_dir().join(format!("jvtest-pixi-{tag}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        root
    }

    /// A Pixi-style env with a python but no ipykernel: no kernels dir at all.
    fn mk_bare_env(prefix: &std::path::Path) {
        fs::create_dir_all(prefix.join("bin")).unwrap();
        mk_exec(&prefix.join("bin/python"), "");
    }

    #[test]
    fn pixi_default_env_is_a_project_env() {
        let root = pixi_root("prefixes");
        let nb_dir = root.join("work/myproj/notebooks");
        fs::create_dir_all(&nb_dir).unwrap();
        let dotvenv = root.join("work/myproj/.venv");
        let pixi = root.join("work/myproj/.pixi/envs/default");
        let outer = root.join("work/.venv");
        for e in [&dotvenv, &pixi, &outer] {
            mk_env(e, "Python 3 (ipykernel)");
        }
        let prefixes = project_env_prefixes(&nb_dir);
        let at = |p: &PathBuf| {
            prefixes
                .iter()
                .position(|x| x == p)
                .unwrap_or_else(|| panic!("{} not in {prefixes:?}", p.display()))
        };
        assert!(at(&dotvenv) < at(&pixi), "the venvs of a dir come before its Pixi env: {prefixes:?}");
        assert!(at(&pixi) < at(&outer), "closest dir first: {prefixes:?}");

        // only the default env counts, and only when the dir exists
        let nb2 = root.join("work/other/nb");
        fs::create_dir_all(&nb2).unwrap();
        fs::create_dir_all(root.join("work/other/.pixi/envs/dev")).unwrap();
        fs::create_dir_all(root.join("work/third/.pixi")).unwrap();
        let none = project_env_prefixes(&nb2);
        assert!(none.iter().all(|p| !p.to_string_lossy().contains(".pixi")), "{none:?}");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn pixi_env_label_names_the_project() {
        assert_eq!(env_label(std::path::Path::new("/x/myproj/.pixi/envs/default")), "myproj-pixi");
        // a named Pixi env keeps its name next to the project's
        assert_eq!(env_label(std::path::Path::new("/x/myproj/.pixi/envs/dev")), "myproj-pixi-dev");
        // no project name to take: just pixi
        assert_eq!(env_label(std::path::Path::new("/.pixi/envs/default")), "pixi");
        // the labels of the other kinds are unchanged
        assert_eq!(env_label(std::path::Path::new("/x/myproj/.venv")), "myproj-.venv");
        assert_eq!(env_label(std::path::Path::new("/home/me/.conda/envs/ml")), "ml");
        // `default` under another `envs` dir is a plain conda env named default
        assert_eq!(env_label(std::path::Path::new("/home/me/.conda/envs/default")), "default");
    }

    #[test]
    fn pixi_env_with_ipykernel_is_listed() {
        let root = pixi_root("listed");
        let pixi = root.join("myproj/.pixi/envs/default");
        mk_env(&pixi, "Python 3 (ipykernel)");
        let mut found: HashMap<String, KernelSpec> = HashMap::new();
        add_conda_kernels(&mut found, std::slice::from_ref(&pixi));
        assert_eq!(found.len(), 1, "{:?}", found.keys().collect::<Vec<_>>());
        let spec = found.values().next().unwrap();
        assert_eq!(spec.argv[0], pixi.join("bin/python").to_string_lossy());
        assert!(spec.display_name.ends_with("(myproj-pixi)"), "display: {}", spec.display_name);
        // and the kernel picker (discover_for_dir) offers it for a notebook inside
        let nb_dir = root.join("myproj/notebooks");
        fs::create_dir_all(&nb_dir).unwrap();
        let listed = discover_for_dir(Some(&nb_dir));
        assert!(
            listed.iter().any(|s| s.argv.first().map(|a| a.as_str()) == Some(&*pixi.join("bin/python").to_string_lossy())),
            "the Pixi env is in the picker: {:?}",
            listed.iter().map(|s| s.display_name.clone()).collect::<Vec<_>>()
        );
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn pixi_env_without_ipykernel_is_not_synthesized() {
        let root = pixi_root("nosynth");
        // control: a venv with a python and no kernels is offered with an
        // ipykernel install, which is what must NOT happen to a Pixi env
        let venv = root.join("myproj/.venv");
        mk_bare_env(&venv);
        let mut found: HashMap<String, KernelSpec> = HashMap::new();
        add_conda_kernels(&mut found, std::slice::from_ref(&venv));
        assert!(
            found.values().any(|s| s.display_name.contains("[installs ipykernel]")),
            "the venv control is synthesized: {:?}",
            found.values().map(|s| s.display_name.clone()).collect::<Vec<_>>()
        );

        // no kernels dir at all
        let pixi = root.join("myproj/.pixi/envs/default");
        mk_bare_env(&pixi);
        let mut found: HashMap<String, KernelSpec> = HashMap::new();
        add_conda_kernels(&mut found, std::slice::from_ref(&pixi));
        assert!(found.is_empty(), "nothing synthesized: {:?}", found.keys().collect::<Vec<_>>());

        // a kernels dir that holds only an R kernel
        let pixi_r = root.join("rproj/.pixi/envs/default");
        mk_bare_env(&pixi_r);
        let kdir = pixi_r.join("share/jupyter/kernels/ir");
        fs::create_dir_all(&kdir).unwrap();
        fs::write(
            kdir.join("kernel.json"),
            r#"{"argv":["R","--slave","-e","IRkernel::main()","--args","{connection_file}"],"display_name":"R","language":"R"}"#,
        )
        .unwrap();
        let mut found: HashMap<String, KernelSpec> = HashMap::new();
        add_conda_kernels(&mut found, std::slice::from_ref(&pixi_r));
        assert!(
            found.values().all(|s| !s.display_name.contains("[installs ipykernel]")
                && s.metadata.pointer("/jupynvim/ensure_ipykernel").is_none()),
            "no python kernel synthesized beside the R one: {:?}",
            found.values().map(|s| s.display_name.clone()).collect::<Vec<_>>()
        );
        assert!(found.values().all(|s| !s.language.eq_ignore_ascii_case("python")));
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn closest_kernel_takes_the_pixi_env() {
        let root = pixi_root("closest");
        let nb_dir = root.join("work/myproj/notebooks");
        fs::create_dir_all(&nb_dir).unwrap();
        let pixi = root.join("work/myproj/.pixi/envs/default");
        mk_env(&pixi, "Python 3 (ipykernel)");
        let got = closest_project_python_kernel(&nb_dir).expect("the Pixi env's kernel");
        assert_eq!(got.argv[0], pixi.join("bin/python").to_string_lossy());

        // a .venv in the same dir takes precedence over the Pixi env
        let dotvenv = root.join("work/myproj/.venv");
        mk_env(&dotvenv, "Python 3 (ipykernel)");
        let got = closest_project_python_kernel(&nb_dir).expect("the .venv's kernel");
        assert_eq!(got.argv[0], dotvenv.join("bin/python").to_string_lossy());
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn closest_kernel_stops_at_a_pixi_python_without_ipykernel() {
        let root = pixi_root("stops");
        let nb_dir = root.join("work/myproj/notebooks");
        fs::create_dir_all(&nb_dir).unwrap();
        // an outer .venv with a kernel, and a closer Pixi env with a python only
        mk_env(&root.join("work/.venv"), "Python 3 (ipykernel)");
        mk_bare_env(&root.join("work/myproj/.pixi/envs/default"));
        assert!(
            closest_project_python_kernel(&nb_dir).is_none(),
            "no ipykernel is installed into a Pixi env, and the outer .venv is not taken instead"
        );
        // python3 alone (no python) counts as a python as well
        let root2 = pixi_root("stops3");
        let nb2 = root2.join("work/myproj/notebooks");
        fs::create_dir_all(&nb2).unwrap();
        mk_env(&root2.join("work/.venv"), "Python 3 (ipykernel)");
        let env3 = root2.join("work/myproj/.pixi/envs/default");
        fs::create_dir_all(env3.join("bin")).unwrap();
        mk_exec(&env3.join("bin/python3"), "");
        assert!(closest_project_python_kernel(&nb2).is_none());
        let _ = fs::remove_dir_all(&root);
        let _ = fs::remove_dir_all(&root2);
    }

    #[test]
    fn closest_kernel_passes_a_pixi_dir_without_python() {
        let root = pixi_root("passes");
        let nb_dir = root.join("work/myproj/notebooks");
        fs::create_dir_all(&nb_dir).unwrap();
        let outer = root.join("work/.venv");
        mk_env(&outer, "Python 3 (ipykernel)");
        fs::create_dir_all(root.join("work/myproj/.pixi/envs/default/lib")).unwrap();
        let got = closest_project_python_kernel(&nb_dir).expect("the outer .venv's kernel");
        assert_eq!(got.argv[0], outer.join("bin/python").to_string_lossy());
        let _ = fs::remove_dir_all(&root);
    }

    // ---- T9: a kernelspec whose interpreter cannot be found ----

    /// A fresh temp root for one test of the broken-kernelspec family.
    fn kb_root(tag: &str) -> PathBuf {
        let root = std::env::temp_dir().join(format!("jvtest-kb-{tag}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        root
    }

    /// A python3-like kernelspec whose argv[0] is `argv0`.
    fn kb_spec(name: &str, argv0: &str) -> KernelSpec {
        KernelSpec {
            name: name.to_string(),
            path: PathBuf::from("/kb/kernels").join(name),
            argv: [argv0, "-m", "ipykernel_launcher", "-f", "{connection_file}"].map(String::from).to_vec(),
            display_name: format!("Python ({name})"),
            language: "python".to_string(),
            interrupt_mode: None,
            env: HashMap::new(),
            metadata: serde_json::Value::Null,
            broken: None,
        }
    }

    fn kb_broken(path: &str, reason: &str) -> Option<Broken> {
        Some(Broken { path: path.to_string(), reason: reason.to_string() })
    }

    /// `spec` with its `env` PATH set to `dirs`.
    fn kb_on_path(mut spec: KernelSpec, dirs: &[&std::path::Path]) -> KernelSpec {
        let joined = std::env::join_paths(dirs).unwrap();
        spec.env.insert("PATH".to_string(), joined.to_string_lossy().into_owned());
        spec
    }

    // kb1: an absolute argv[0] that is not there
    #[test]
    fn kb1_an_absolute_interpreter_that_is_missing_is_broken() {
        let spec = kb_spec("python3", "/nonexistent/jnv-kb1/bin/python");
        assert_eq!(
            interpreter_problem(&spec),
            kb_broken("/nonexistent/jnv-kb1/bin/python", "missing"),
            "a missing absolute argv[0]"
        );
        // {resource_dir} is the kernelspec's directory, as the launch has it
        let root = kb_root("kb1-res");
        let mut spec = kb_spec("rk", "{resource_dir}/run-kernel");
        spec.path = root.clone();
        let want = format!("{}/run-kernel", root.display());
        assert_eq!(interpreter_problem(&spec), kb_broken(&want, "missing"), "the placeholder is replaced before the check");
        mk_exec(&root.join("run-kernel"), "#!/bin/sh\n");
        assert_eq!(interpreter_problem(&spec), None, "and the file it names is found");
        let _ = fs::remove_dir_all(&root);
    }

    // kb2: a link whose target is gone
    #[test]
    fn kb2_a_dangling_link_is_broken() {
        let root = kb_root("kb2");
        fs::create_dir_all(root.join("venv/bin")).unwrap();
        let link = root.join("venv/bin/python");
        std::os::unix::fs::symlink(root.join("base-python-was-removed/bin/python3"), &link).unwrap();
        let spec = kb_spec("python3", &link.to_string_lossy());
        assert_eq!(interpreter_problem(&spec), kb_broken(&link.to_string_lossy(), "missing"));
        // the same link with its target in place is a working interpreter
        mk_exec(&root.join("base-python-was-removed/bin/python3"), "");
        assert_eq!(interpreter_problem(&spec), None);
        let _ = fs::remove_dir_all(&root);
    }

    // kb3 (H0006): a file that cannot be executed
    #[test]
    fn kb3_an_interpreter_that_is_not_executable_is_broken() {
        let root = kb_root("kb3");
        let plain = root.join("python");
        fs::write(&plain, "#!/bin/sh\n").unwrap();
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&plain, fs::Permissions::from_mode(0o644)).unwrap();
        let spec = kb_spec("python3", &plain.to_string_lossy());
        assert_eq!(interpreter_problem(&spec), kb_broken(&plain.to_string_lossy(), "not executable"));
        // a directory cannot be executed either
        let spec = kb_spec("python3", &root.to_string_lossy());
        assert_eq!(interpreter_problem(&spec), kb_broken(&root.to_string_lossy(), "not executable"));
        fs::set_permissions(&plain, fs::Permissions::from_mode(0o755)).unwrap();
        assert_eq!(interpreter_problem(&kb_spec("python3", &plain.to_string_lossy())), None);
        let _ = fs::remove_dir_all(&root);
    }

    // kb4 (H0007): a script whose interpreter is gone
    #[test]
    fn kb4_a_script_whose_shebang_interpreter_is_missing_is_broken() {
        let root = kb_root("kb4");
        let script = root.join("kernel.sh");
        mk_exec(&script, "#!/nonexistent/jnv-kb4/bin/python3\nprint('x')\n");
        let spec = kb_spec("py", &script.to_string_lossy());
        assert_eq!(
            interpreter_problem(&spec),
            kb_broken("/nonexistent/jnv-kb4/bin/python3", "missing"),
            "the interpreter named by #! is what is missing"
        );
        // a space after #! and arguments after the interpreter
        mk_exec(&script, "#! /nonexistent/jnv-kb4/bin/python3 -u\n");
        assert_eq!(interpreter_problem(&spec), kb_broken("/nonexistent/jnv-kb4/bin/python3", "missing"));
        // an interpreter that is there gives a working kernel
        mk_exec(&script, "#!/bin/sh\necho hi\n");
        assert_eq!(interpreter_problem(&spec), None);
        // a file with no #! (a binary) is not read as a script
        mk_exec(&script, "\x7fELF not a script /nonexistent/x\n");
        assert_eq!(interpreter_problem(&spec), None);
        let _ = fs::remove_dir_all(&root);
    }

    // kb5 (H0008): #!/usr/bin/env name, with name on the kernel's PATH or not
    #[test]
    fn kb5_a_env_shebang_names_a_program_that_must_be_on_the_path() {
        let root = kb_root("kb5");
        let bin = root.join("bin");
        let empty = root.join("empty");
        fs::create_dir_all(&empty).unwrap();
        mk_exec(&bin.join("jnv-kb5-prog"), "");
        let script = root.join("kernel.sh");
        mk_exec(&script, "#!/usr/bin/env jnv-kb5-prog\n");
        let base = kb_spec("py", &script.to_string_lossy());
        assert_eq!(interpreter_problem(&kb_on_path(base.clone(), &[&empty])), kb_broken("jnv-kb5-prog", "not on PATH"));
        assert_eq!(interpreter_problem(&kb_on_path(base.clone(), &[&empty, &bin])), None);
        // env -S and NAME=value words before the program name
        mk_exec(&script, "#!/usr/bin/env -S jnv-kb5-prog -u\n");
        assert_eq!(interpreter_problem(&kb_on_path(base.clone(), &[&empty])), kb_broken("jnv-kb5-prog", "not on PATH"));
        assert_eq!(interpreter_problem(&kb_on_path(base.clone(), &[&bin])), None);
        mk_exec(&script, "#!/usr/bin/env A=1 jnv-kb5-prog\n");
        assert_eq!(interpreter_problem(&kb_on_path(base.clone(), &[&empty])), kb_broken("jnv-kb5-prog", "not on PATH"));
        // an env option this check does not model is never read as a broken kernel
        mk_exec(&script, "#!/usr/bin/env -u HOME jnv-kb5-prog\n");
        assert_eq!(interpreter_problem(&kb_on_path(base.clone(), &[&empty])), None);
        let _ = fs::remove_dir_all(&root);
    }

    // kb6: a bare name is looked up on the kernel's PATH: the spec's env first, else the backend's
    #[test]
    fn kb6_a_bare_interpreter_name_is_looked_up_on_the_kernels_path() {
        let root = kb_root("kb6");
        let with = root.join("with");
        let without = root.join("without");
        fs::create_dir_all(&without).unwrap();
        mk_exec(&with.join("jnvpy"), "");
        // a file of that name without the execute bits is not an executable
        fs::write(without.join("jnvpy"), "").unwrap();
        let spec = kb_spec("p", "jnvpy");
        // the regression guard: a working bare name on the spec's own PATH is not broken
        assert_eq!(interpreter_problem(&kb_on_path(spec.clone(), &[&without, &with])), None);
        assert_eq!(
            interpreter_problem(&kb_on_path(spec.clone(), &[&without])),
            kb_broken("jnvpy", "not on PATH"),
            "off the spec's PATH"
        );
        // the spec's PATH wins over the backend's
        let backend = std::env::join_paths([&with]).unwrap();
        assert_eq!(
            problem_in(&kb_on_path(spec.clone(), &[&without]), Some(backend.as_os_str())),
            kb_broken("jnvpy", "not on PATH")
        );
        // with none of its own, the backend's PATH decides
        assert_eq!(problem_in(&spec, Some(backend.as_os_str())), None);
        let other = std::env::join_paths([&without]).unwrap();
        assert_eq!(problem_in(&spec, Some(other.as_os_str())), kb_broken("jnvpy", "not on PATH"));
        // a PATH entry that is relative cannot be resolved here (the kernel runs in the notebook's
        // directory): never read as broken
        let rel = std::env::join_paths(["bin"]).unwrap();
        assert_eq!(problem_in(&spec, Some(rel.as_os_str())), None);
        let _ = fs::remove_dir_all(&root);
    }

    // kb7: a working spec, and the specs this check cannot judge, give None
    #[test]
    fn kb7_a_working_spec_is_not_broken() {
        let root = kb_root("kb7");
        mk_exec(&root.join("bin/python"), "");
        assert_eq!(interpreter_problem(&kb_spec("python3", &root.join("bin/python").to_string_lossy())), None);
        let mut empty = kb_spec("none", "x");
        empty.argv.clear();
        assert_eq!(interpreter_problem(&empty), None, "no argv");
        // a path with a slash that is not absolute is resolved in the kernel's own directory
        assert_eq!(interpreter_problem(&kb_spec("rel", "bin/jnv-kb7-nowhere")), None);
        let _ = fs::remove_dir_all(&root);
    }

    fn kb_all(specs: &[(&str, &str, Option<Broken>)]) -> Vec<KernelSpec> {
        specs
            .iter()
            .map(|(name, lang, broken)| {
                let mut s = kb_spec(name, "/kb/python");
                s.language = lang.to_string();
                s.broken = broken.clone();
                s
            })
            .collect()
    }

    fn gone() -> Option<Broken> {
        kb_broken("/nonexistent/jnv-miniconda3/bin/python", "missing")
    }

    // kb8: the notebook's own spec is broken: the prefix match that works replaces it
    #[test]
    fn kb8_a_broken_exact_match_is_replaced_by_a_working_prefix_match() {
        let all = kb_all(&[("python3", "python", gone()), ("python3-broken-too", "python", gone()), ("python3-ok", "python", None)]);
        match choose_default(&all, "python3", Some("python")) {
            Choice::Found { spec, replaced } => {
                assert_eq!(spec.name, "python3-ok");
                assert_eq!(replaced, Some(("python3".to_string(), gone().unwrap())), "what was replaced and why");
            }
            other => panic!("{other:?}"),
        }
    }

    // kb9: no prefix match works: the language match does
    #[test]
    fn kb9_a_broken_exact_match_is_replaced_by_the_language_match() {
        let all = kb_all(&[("ir", "r", None), ("python3", "python", gone()), ("other-py", "python", None)]);
        match choose_default(&all, "python3", Some("python")) {
            Choice::Found { spec, replaced } => {
                assert_eq!(spec.name, "other-py");
                assert_eq!(replaced.map(|(n, _)| n), Some("python3".to_string()));
            }
            other => panic!("{other:?}"),
        }
        // a language that is given in other case still matches
        assert!(matches!(choose_default(&all, "python3", Some("PYTHON")), Choice::Found { .. }));
        // a broken prefix match is passed over for a working one, and nothing was replaced then
        let all = kb_all(&[("julia-1.10", "julia", gone()), ("julia-1.12", "julia", None)]);
        match choose_default(&all, "julia", Some("julia")) {
            Choice::Found { spec, replaced } => {
                assert_eq!(spec.name, "julia-1.12");
                assert_eq!(replaced, None, "the notebook named no spec that exists");
            }
            other => panic!("{other:?}"),
        }
    }

    // kb10: every candidate is broken
    #[test]
    fn kb10_when_every_candidate_is_broken_none_is_working_and_each_is_listed() {
        let all = kb_all(&[
            ("python3", "python", gone()),
            ("python3-a", "python", kb_broken("python", "not on PATH")),
            ("py-lang", "python", kb_broken("/gone/py", "missing")),
            ("ir", "r", None),
        ]);
        match choose_default(&all, "python3", Some("python")) {
            Choice::NoneWorking { name, broken } => {
                assert_eq!(name, "python3");
                let names: Vec<&str> = broken.iter().map(|(n, _)| n.as_str()).collect();
                assert_eq!(names, ["python3", "python3-a", "py-lang"], "each once, the best match first");
                assert_eq!(broken[1].1, kb_broken("python", "not on PATH").unwrap());
            }
            other => panic!("{other:?}"),
        }
        // nothing that matches: no match, however many specs are broken
        let all = kb_all(&[("ir", "r", gone()), ("python3", "python", gone())]);
        assert!(matches!(choose_default(&all, "julia-1.10", Some("julia")), Choice::NoMatch));
        assert!(matches!(choose_default(&all, "julia-1.10", None), Choice::NoMatch));
        assert!(matches!(choose_default(&[], "python3", Some("python")), Choice::NoMatch));
    }

    // kb11: a working exact match wins
    #[test]
    fn kb11_a_working_exact_match_wins() {
        let all = kb_all(&[("python3-a", "python", gone()), ("python3", "python", None), ("python3-b", "python", None)]);
        match choose_default(&all, "python3", Some("python")) {
            Choice::Found { spec, replaced } => {
                assert_eq!(spec.name, "python3");
                assert_eq!(replaced, None);
            }
            other => panic!("{other:?}"),
        }
    }

    // kb12: a venv whose python is a link to a removed interpreter
    #[test]
    fn kb12_a_venv_whose_python_dangles_is_listed_broken_and_the_walk_goes_on() {
        let root = kb_root("kb12");
        let nb_dir = root.join("work/proj/notebooks");
        fs::create_dir_all(&nb_dir).unwrap();
        // the closest env: a registered kernel (argv "python") and a bin/python that dangles
        let venv = root.join("work/proj/.venv");
        mk_env(&venv, "Python 3 (ipykernel)");
        fs::remove_file(venv.join("bin/python")).unwrap();
        std::os::unix::fs::symlink(root.join("removed-base/bin/python3"), venv.join("bin/python")).unwrap();
        // the env above it works
        let outer = root.join("work/.venv");
        mk_env(&outer, "Python 3 (ipykernel)");

        let mut found: HashMap<String, KernelSpec> = HashMap::new();
        add_conda_kernels(&mut found, std::slice::from_ref(&venv));
        let spec = found.values().next().expect("the venv's kernel is listed, not dropped");
        assert_eq!(
            spec.argv[0],
            venv.join("bin/python").to_string_lossy(),
            "the bare python is rewritten to the venv's link even though it dangles, so no python from PATH runs instead"
        );
        assert_eq!(interpreter_problem(spec), kb_broken(&venv.join("bin/python").to_string_lossy(), "missing"));

        let closest = closest_project_python_kernel(&nb_dir).expect("the env above the broken one");
        assert_eq!(closest.argv[0], outer.join("bin/python").to_string_lossy(), "the broken env is passed over");
        assert!(closest.broken.is_none());

        // discovery for the notebook's directory marks the broken one and not the working one
        let listed = discover_for_dir(Some(&nb_dir));
        let at = |p: &std::path::Path| listed.iter().find(|s| s.argv.first().map(|a| a.as_str()) == Some(&*p.join("bin/python").to_string_lossy())).cloned();
        let broken = at(&venv).expect("the broken env is listed");
        assert_eq!(broken.broken, kb_broken(&venv.join("bin/python").to_string_lossy(), "missing"));
        assert_eq!(at(&outer).expect("the working env is listed").broken, None);

        // with no working env above, the walk finds none
        let lone = root.join("alone/proj/.venv");
        mk_env(&lone, "Python 3 (ipykernel)");
        fs::remove_file(lone.join("bin/python")).unwrap();
        std::os::unix::fs::symlink(root.join("removed-base/bin/python3"), lone.join("bin/python")).unwrap();
        let nb2 = root.join("alone/proj/notebooks");
        fs::create_dir_all(&nb2).unwrap();
        assert!(closest_project_python_kernel(&nb2).is_none());

        // the env that is offered with an ipykernel install: its python is checked like any argv[0]
        let bare = root.join("synth/proj/.venv");
        fs::create_dir_all(bare.join("bin")).unwrap();
        std::os::unix::fs::symlink(root.join("removed-base/bin/python3"), bare.join("bin/python")).unwrap();
        let mut found: HashMap<String, KernelSpec> = HashMap::new();
        add_conda_kernels(&mut found, std::slice::from_ref(&bare));
        let synth = found.values().next().expect("the env is listed with an ipykernel install, broken");
        assert!(synth.display_name.contains("[installs ipykernel]"), "{}", synth.display_name);
        assert_eq!(interpreter_problem(synth), kb_broken(&bare.join("bin/python").to_string_lossy(), "missing"));
        let nb3 = root.join("synth/proj/notebooks");
        fs::create_dir_all(&nb3).unwrap();
        assert!(closest_project_python_kernel(&nb3).is_none(), "a broken env is not taken for the notebook");
        let _ = fs::remove_dir_all(&root);
    }

    // kb13: the texts of a start that cannot happen
    #[test]
    fn kb13_start_error_texts() {
        let b = Broken { path: "/x/bin/python".into(), reason: "missing".into() };
        assert_eq!(start_error("python3", &b).to_string(), "kernel 'python3' cannot start: /x/bin/python is missing");
        let b = Broken { path: "python".into(), reason: "not on PATH".into() };
        assert_eq!(start_error("py", &b).to_string(), "kernel 'py' cannot start: python was not found on PATH");
        let b = Broken { path: "/x/python".into(), reason: "not executable".into() };
        assert_eq!(start_error("py", &b).to_string(), "kernel 'py' cannot start: /x/python is not executable");
        let list = vec![
            ("jnvbroken".to_string(), Broken { path: "/x/python".into(), reason: "missing".into() }),
            ("b".to_string(), Broken { path: "python".into(), reason: "not on PATH".into() }),
        ];
        assert_eq!(
            no_working_error("jnvbroken", &list).to_string(),
            "no working kernel for 'jnvbroken': 'jnvbroken' /x/python is missing; 'b' python is not on PATH"
        );
        // one line, whatever the names hold
        assert!(!start_error("a", &Broken { path: "/x".into(), reason: "missing".into() }).to_string().contains('\n'));
    }

    // the kernel list says which specs are broken, and only those
    #[test]
    fn kb14_the_broken_field_is_serialized_only_when_set() {
        let mut spec = kb_spec("python3", "/nonexistent/x");
        let v = serde_json::to_value(&spec).unwrap();
        assert!(v.get("broken").is_none(), "{v}");
        spec.broken = interpreter_problem(&spec);
        let v = serde_json::to_value(&spec).unwrap();
        assert_eq!(v["broken"], serde_json::json!({ "path": "/nonexistent/x", "reason": "missing" }));
        // and a spec that comes back from a list without the field is not broken
        let back: KernelSpec = serde_json::from_value(serde_json::to_value(kb_spec("a", "/x")).unwrap()).unwrap();
        assert!(back.broken.is_none());
    }

    // ---- a launcher script's #! line: judged only when it is read whole and the way every kernel and env read it ----

    /// A script at `path` whose first line is `line`, then a body.
    fn kb_script(path: &std::path::Path, line: &str) {
        mk_exec(path, &format!("{line}\nexec true\n"));
    }

    /// The `#!` line of a script naming `interp`, and its length in bytes.
    fn kb_line(interp: &str) -> (String, usize) {
        let line = format!("#!{interp}");
        let n = line.len();
        (line, n)
    }

    // kb15: a line that does not end within the first 128 bytes was not read whole by every kernel
    #[test]
    fn kb15_a_shebang_line_not_read_whole_is_not_judged() {
        let root = kb_root("kb15");
        let script = root.join("kernel.sh");
        let spec = kb_spec("py", &script.to_string_lossy());
        // (i) a long line naming an interpreter that is there (a link to /bin/sh)
        let mut deep = root.clone();
        while kb_line(&format!("{}/py", deep.display())).1 < 300 {
            deep = deep.join("d".repeat(40));
        }
        fs::create_dir_all(&deep).unwrap();
        std::os::unix::fs::symlink("/bin/sh", deep.join("py")).unwrap();
        let (line, n) = kb_line(&format!("{}/py", deep.display()));
        assert!((300..=500).contains(&n), "the line is {n} bytes");
        assert!(deep.join("py").exists());
        kb_script(&script, &line);
        assert_eq!(interpreter_problem(&spec), None, "a {n} byte line naming an interpreter that is there");
        // (ii) an absent interpreter on a line of 140 to 200 bytes
        let (line, n) = kb_line(&format!("/nonexistent/jnv-kb15/{}/python", "x".repeat(130)));
        assert!((140..=200).contains(&n), "the line is {n} bytes");
        kb_script(&script, &line);
        assert_eq!(interpreter_problem(&spec), None, "a {n} byte line naming an interpreter that is gone");
        // the edge: a line of 127 bytes ends inside the 128 every kernel reads, one of 128 bytes does not
        let (line, n) = kb_line(&format!("/nonexistent/jnv-kb15/{}/python", "x".repeat(96)));
        assert_eq!(n, 127);
        kb_script(&script, &line);
        assert_eq!(
            interpreter_problem(&spec),
            kb_broken(&line[2..], "missing"),
            "a line of {n} bytes is read whole and judged, on the whole path"
        );
        let (line, n) = kb_line(&format!("/nonexistent/jnv-kb15/{}/python", "x".repeat(97)));
        assert_eq!(n, 128);
        kb_script(&script, &line);
        assert_eq!(interpreter_problem(&spec), None, "a line of {n} bytes is not");
        // an env line that long is not judged either
        let (line, n) = kb_line(&format!("/usr/bin/env -S JNV_KB15_PAD={} jnv-kb15", "x".repeat(130)));
        assert!(n > 128, "the line is {n} bytes");
        kb_script(&script, &line);
        let empty = root.join("empty");
        fs::create_dir_all(&empty).unwrap();
        assert_eq!(interpreter_problem(&kb_on_path(spec.clone(), &[&empty])), None);
        // (iii) the guard: a short line with an interpreter that is gone is still missing
        kb_script(&script, "#!/nonexistent/jnv-kb15/python");
        assert_eq!(interpreter_problem(&spec), kb_broken("/nonexistent/jnv-kb15/python", "missing"));
        let _ = fs::remove_dir_all(&root);
    }

    // kb16: env -S unquotes, unescapes and expands what it is given, so a word it would rewrite is not the program's name
    #[test]
    fn kb16_env_words_env_rewrites_are_not_judged() {
        let root = kb_root("kb16");
        let empty = root.join("empty");
        fs::create_dir_all(&empty).unwrap();
        let script = root.join("kernel.sh");
        let spec = kb_on_path(kb_spec("py", &script.to_string_lossy()), &[&empty]);
        for line in [
            r#"#!/usr/bin/env -S "jnv-kb16" -u"#,
            "#!/usr/bin/env -S 'jnv-kb16' -u",
            r#"#!/usr/bin/env -S jnv"kb16" -u"#,
            r"#!/usr/bin/env -S jnv-kb16\c -u",
            "#!/usr/bin/env -S ${JNVKB16} -u",
            "#!/usr/bin/env -S $JNVKB16 -u",
            r#"#!/usr/bin/env --split-string "jnv-kb16" -u"#,
            r#"#!/usr/bin/env "jnv-kb16""#,
        ] {
            kb_script(&script, line);
            assert_eq!(interpreter_problem(&spec), None, "{line}");
        }
        // the guards: the same shapes with nothing to rewrite are judged
        for line in ["#!/usr/bin/env -S jnv-kb16 -u", "#!/usr/bin/env --split-string jnv-kb16 -u", "#!/usr/bin/env jnv-kb16"] {
            kb_script(&script, line);
            assert_eq!(interpreter_problem(&spec), kb_broken("jnv-kb16", "not on PATH"), "{line}");
        }
        let _ = fs::remove_dir_all(&root);
    }

    // kb17: env looks the program up on the PATH an assignment before it sets
    #[test]
    fn kb17_a_path_assignment_before_the_program_is_not_judged() {
        let root = kb_root("kb17");
        let bin = root.join("bin");
        let empty = root.join("empty");
        fs::create_dir_all(&empty).unwrap();
        mk_exec(&bin.join("jnv-kb17"), "");
        let script = root.join("kernel.sh");
        let spec = kb_on_path(kb_spec("py", &script.to_string_lossy()), &[&empty]);
        let b = bin.display();
        for line in [
            format!("#!/usr/bin/env PATH={b} jnv-kb17"),
            format!("#!/usr/bin/env -S PATH={b} jnv-kb17"),
            format!("#!/usr/bin/env -S PATH={b} jnv-kb17 -u"),
            format!("#!/usr/bin/env A=1 PATH={b} jnv-kb17"),
            "#!/usr/bin/env PATH= jnv-kb17".to_string(),
        ] {
            kb_script(&script, &line);
            assert_eq!(interpreter_problem(&spec), None, "{line}");
        }
        // the guards: other assignments leave the lookup on the kernel's PATH
        for line in [
            "#!/usr/bin/env A=1 jnv-kb17",
            "#!/usr/bin/env MYPATH=/x jnv-kb17",
            "#!/usr/bin/env A=PATH jnv-kb17",
            "#!/usr/bin/env -S A=1 B=2 jnv-kb17 -u",
        ] {
            kb_script(&script, line);
            assert_eq!(interpreter_problem(&spec), kb_broken("jnv-kb17", "not on PATH"), "{line}");
        }
        let _ = fs::remove_dir_all(&root);
    }

    // kb18: a #! line is split on a space or a tab, and on no other character
    #[test]
    fn kb18_a_shebang_path_is_split_on_space_and_tab_only() {
        // short names: each line stays under the 128 bytes every kernel reads
        let root = std::env::temp_dir().join(format!("jvkb18-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        let script = root.join("kernel.sh");
        let spec = kb_spec("py", &script.to_string_lossy());
        for name in ["我的\u{3000}环境", "my\u{a0}env"] {
            let py = root.join(name).join("p");
            fs::create_dir_all(py.parent().unwrap()).unwrap();
            std::os::unix::fs::symlink("/bin/sh", &py).unwrap();
            let (line, n) = kb_line(&py.to_string_lossy());
            assert!(n < 128, "the line is {n} bytes");
            kb_script(&script, &line);
            assert_eq!(interpreter_problem(&spec), None, "{line}");
        }
        // an interpreter that is gone is named whole
        for sp in ['\u{a0}', '\u{85}', '\u{1680}', '\u{2003}', '\u{2028}', '\u{3000}'] {
            let path = format!("/nonexistent/已删除{sp}环境/bin/python");
            kb_script(&script, &format!("#!{path}"));
            assert_eq!(interpreter_problem(&spec), kb_broken(&path, "missing"), "U+{:04X} in the path", sp as u32);
        }
        // and a space or a tab ends it
        for sep in [" -u", "\t-u", " \t "] {
            kb_script(&script, &format!("#!/nonexistent/jnv-kb18/python{sep}"));
            assert_eq!(interpreter_problem(&spec), kb_broken("/nonexistent/jnv-kb18/python", "missing"), "{sep:?}");
        }
        // an env program is split the same way
        let empty = root.join("empty");
        fs::create_dir_all(&empty).unwrap();
        kb_script(&script, "#!/usr/bin/env\tjnv-kb18\t-u");
        assert_eq!(interpreter_problem(&kb_on_path(spec.clone(), &[&empty])), kb_broken("jnv-kb18", "not on PATH"));
        kb_script(&script, "#!/usr/bin/env jnv\u{3000}kb18");
        assert_eq!(interpreter_problem(&kb_on_path(spec.clone(), &[&empty])), kb_broken("jnv\u{3000}kb18", "not on PATH"));
        let _ = fs::remove_dir_all(&root);
    }

    // kb19: macOS ends the line at a '#', Linux does not
    #[test]
    fn kb19_a_hash_in_the_shebang_line_is_not_judged() {
        let root = kb_root("kb19");
        let empty = root.join("empty");
        fs::create_dir_all(&empty).unwrap();
        let script = root.join("kernel.sh");
        let spec = kb_on_path(kb_spec("py", &script.to_string_lossy()), &[&empty]);
        for line in [
            "#!/usr/bin/env jnv-kb19#x",
            "#!/nonexistent/jnv#kb19/python",
            "#!/usr/bin/env jnv-kb19 #x",
            "#!/nonexistent/jnv-kb19/python # x",
        ] {
            kb_script(&script, line);
            assert_eq!(interpreter_problem(&spec), None, "{line}");
        }
        // the guards: the same lines without the '#' are judged
        kb_script(&script, "#!/usr/bin/env jnv-kb19");
        assert_eq!(interpreter_problem(&spec), kb_broken("jnv-kb19", "not on PATH"));
        kb_script(&script, "#!/nonexistent/jnv-kb19/python");
        assert_eq!(interpreter_problem(&spec), kb_broken("/nonexistent/jnv-kb19/python", "missing"));
        let _ = fs::remove_dir_all(&root);
    }

    // kb19b: a control byte other than a tab is read differently by each kernel
    #[test]
    fn kb19b_a_control_byte_in_the_shebang_line_is_not_judged() {
        let root = kb_root("kb19b");
        let empty = root.join("empty");
        fs::create_dir_all(&empty).unwrap();
        let script = root.join("kernel.sh");
        let spec = kb_on_path(kb_spec("py", &script.to_string_lossy()), &[&empty]);
        for line in [
            "#!/nonexistent/jnv-kb19b/python\r",
            "#!/usr/bin/env jnv-kb19b\r",
            "#!/nonexistent/jnv-kb19b/python\u{b} -u",
            "#!/nonexistent/jnv-kb19b/python\u{c}",
            "#!/nonexistent/jnv-kb19b/\u{7f}python",
            "#!/nonexistent/jnv-kb19b/\u{1b}[0mpython",
        ] {
            kb_script(&script, line);
            assert_eq!(interpreter_problem(&spec), None, "{line:?}");
        }
        // a NUL ends the text the kernel reads as the line
        mk_exec(&script, "#!/nonexistent/jnv-kb19b/python\0 x\n");
        assert_eq!(interpreter_problem(&spec), None, "a NUL");
        let _ = fs::remove_dir_all(&root);
    }

    // kb19c: a Linux path may be any bytes, and the line is read as bytes
    #[cfg(target_os = "linux")]
    #[test]
    fn kb19c_a_shebang_path_that_is_not_utf8_is_read_as_bytes() {
        use std::os::unix::ffi::OsStrExt;
        use std::os::unix::fs::PermissionsExt;
        let root = kb_root("kb19c");
        let empty = root.join("empty");
        fs::create_dir_all(&empty).unwrap();
        let script = root.join("kernel.sh");
        let spec = kb_on_path(kb_spec("py", &script.to_string_lossy()), &[&empty]);
        let write = |line: &[u8]| {
            let mut bytes = line.to_vec();
            bytes.extend_from_slice(b"\nexec true\n");
            fs::write(&script, bytes).unwrap();
            fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();
        };
        // a directory whose name is Latin-1: the interpreter in it is there
        let dir = root.join(std::ffi::OsStr::from_bytes(b"caf\xe9"));
        fs::create_dir_all(&dir).unwrap();
        std::os::unix::fs::symlink("/bin/sh", dir.join("python")).unwrap();
        let mut line = b"#!".to_vec();
        line.extend_from_slice(dir.join("python").as_os_str().as_bytes());
        write(&line);
        assert_eq!(interpreter_problem(&spec), None, "an interpreter in a directory that is not UTF-8");
        // one that is not there is named by the lossy text of its path
        let mut line = b"#!/nonexistent/caf\xe9/python".to_vec();
        write(&line);
        assert_eq!(interpreter_problem(&spec), kb_broken("/nonexistent/caf\u{fffd}/python", "missing"));
        // an env program whose name is not UTF-8 is not looked up
        line = b"#!/usr/bin/env caf\xe9".to_vec();
        write(&line);
        assert_eq!(interpreter_problem(&spec), None);
        // and a path that is a program with a slash is judged on its bytes
        line = b"#!/usr/bin/env /nonexistent/caf\xe9/prog".to_vec();
        write(&line);
        assert_eq!(interpreter_problem(&spec), kb_broken("/nonexistent/caf\u{fffd}/prog", "missing"));
        let _ = fs::remove_dir_all(&root);
    }
}
