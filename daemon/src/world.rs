use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard};

use typst::World;
use typst::diag::{FileError, FileResult};
use typst::foundations::{Bytes, Datetime, Duration};
use typst::syntax::package::PackageSpec;
use typst::syntax::{FileId, RootedPath, Source, VirtualPath, VirtualRoot};
use typst::text::{Font, FontBook};
use typst::utils::LazyHash;
use typst::{Library, LibraryExt};

const MITEX_MOD_TYP: &[u8] = include_bytes!("../assets/mitex/specs/mod.typ");
const MITEX_PRELUDE_TYP: &[u8] = include_bytes!("../assets/mitex/specs/prelude.typ");
const MITEX_STANDARD_TYP: &[u8] = include_bytes!("../assets/mitex/specs/latex/standard.typ");

pub const MAIN_VPATH: &str = "/__mathpeek_main.typ";
pub const LATEX_EXPR_VPATH: &str = "/__mathpeek_latex_expr.txt";
pub const MITEX_MOD_VPATH: &str = "/__mathpeek_mitex/specs/mod.typ";
const MITEX_PRELUDE_VPATH: &str = "/__mathpeek_mitex/specs/prelude.typ";
const MITEX_STANDARD_VPATH: &str = "/__mathpeek_mitex/specs/latex/standard.typ";

/// Immutable assets loaded once at daemon startup and shared across all requests.
pub struct SharedAssets {
    pub library: LazyHash<Library>,
    pub book: LazyHash<FontBook>,
    pub fonts: Vec<Font>,
    pub main_id: FileId,
    pub latex_expr_id: FileId,
    mitex_sources: HashMap<FileId, Source>,
    mitex_bytes: HashMap<FileId, Bytes>,
    package_roots: Vec<PathBuf>,
}

impl SharedAssets {
    pub fn load() -> Self {
        let mut fonts = Vec::new();
        for data in typst_assets::fonts() {
            let bytes = Bytes::new(data);
            fonts.extend(Font::iter(bytes));
        }
        let book = LazyHash::new(FontBook::from_fonts(&fonts));
        let library = LazyHash::new(Library::default());

        let main_id = project_file_id(MAIN_VPATH);
        let latex_expr_id = project_file_id(LATEX_EXPR_VPATH);

        let mut mitex_sources = HashMap::new();
        let mut mitex_bytes = HashMap::new();
        for (vpath, raw) in [
            (MITEX_MOD_VPATH, MITEX_MOD_TYP),
            (MITEX_PRELUDE_VPATH, MITEX_PRELUDE_TYP),
            (MITEX_STANDARD_VPATH, MITEX_STANDARD_TYP),
        ] {
            let id = project_file_id(vpath);
            let text = std::str::from_utf8(raw).expect("embedded mitex spec must be UTF-8");
            mitex_sources.insert(id, Source::new(id, text.to_string()));
            mitex_bytes.insert(id, Bytes::new(raw));
        }

        let package_roots = discover_local_package_roots();

        Self {
            library,
            book,
            fonts,
            main_id,
            latex_expr_id,
            mitex_sources,
            mitex_bytes,
            package_roots,
        }
    }
}

fn project_file_id(vpath: &str) -> FileId {
    let vp = VirtualPath::new(vpath).expect("valid internal virtual path");
    FileId::new(RootedPath::new(VirtualRoot::Project, vp))
}

/// Resolves `<root>/<namespace>/<name>/<version>` inside one of `roots`, rejecting
/// candidate directories that resolve outside their root (e.g. via symlinks).
fn find_local_package_dir_in(roots: &[PathBuf], spec: &PackageSpec) -> Option<PathBuf> {
    let rel = format!("{}/{}/{}", spec.namespace, spec.name, spec.version);
    for base in roots {
        // Canonicalize the root too: `canon.starts_with` must compare real paths on
        // both sides, otherwise a symlinked root (e.g. a linked XDG cache dir) either
        // rejects valid packages or hides an escape.
        let Ok(canon_base) = std::fs::canonicalize(base) else {
            continue;
        };
        let candidate = canon_base.join(&rel);
        let Ok(canon) = std::fs::canonicalize(&candidate) else {
            continue;
        };
        if canon.is_dir() && canon.starts_with(&canon_base) {
            return Some(canon);
        }
    }
    None
}

/// Locks a per-request cache, recovering the guard if a previous holder panicked.
fn lock_cache<T>(cache: &Mutex<T>) -> MutexGuard<'_, T> {
    cache
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn discover_local_package_roots() -> Vec<PathBuf> {
    let mut roots = Vec::new();
    if let Some(p) = std::env::var_os("TYPST_PACKAGE_CACHE_PATH") {
        let path = PathBuf::from(p);
        if path.is_dir() {
            roots.push(path);
        }
    }
    if let Some(p) = std::env::var_os("XDG_CACHE_HOME") {
        let path = PathBuf::from(p).join("typst/packages");
        if path.is_dir() {
            roots.push(path);
        }
    }
    if let Some(p) = std::env::var_os("XDG_DATA_HOME") {
        let path = PathBuf::from(p).join("typst/packages");
        if path.is_dir() {
            roots.push(path);
        }
    }
    if let Some(home) = std::env::var_os("HOME") {
        let home = PathBuf::from(home);
        for rel in [
            ".cache/typst/packages",
            ".local/share/typst/packages",
            "Library/Caches/typst/packages",
            "Library/Application Support/typst/packages",
        ] {
            let path = home.join(rel);
            if path.is_dir() {
                roots.push(path);
            }
        }
    }
    roots
}

/// Per-request lightweight Typst World borrowing shared fonts, standard library,
/// and embedded mitex specs while exposing only the active main source and optional
/// read-only `root` directory.
pub struct MathpeekWorld<'a> {
    shared: &'a SharedAssets,
    main: Source,
    latex_expr: Option<Bytes>,
    canon_root: Option<PathBuf>,
    source_cache: Mutex<HashMap<FileId, FileResult<Source>>>,
    file_cache: Mutex<HashMap<FileId, FileResult<Bytes>>>,
}

impl<'a> MathpeekWorld<'a> {
    pub fn new(
        shared: &'a SharedAssets,
        main_text: String,
        latex_expr: Option<String>,
        root: Option<&str>,
    ) -> Self {
        let canon_root = root
            .filter(|r| !r.is_empty())
            .and_then(|r| std::fs::canonicalize(Path::new(r)).ok())
            .filter(|p| p.is_dir());

        Self {
            shared,
            main: Source::new(shared.main_id, main_text),
            latex_expr: latex_expr.map(Bytes::from_string),
            canon_root,
            source_cache: Mutex::new(HashMap::new()),
            file_cache: Mutex::new(HashMap::new()),
        }
    }

    fn resolve_real_path(&self, id: FileId) -> FileResult<PathBuf> {
        let base = match id.root() {
            VirtualRoot::Project => {
                self.canon_root.as_ref().cloned().ok_or_else(|| {
                    FileError::NotFound(PathBuf::from(id.vpath().get_with_slash()))
                })?
            }
            VirtualRoot::Package(spec) => self.find_local_package_dir(spec).ok_or_else(|| {
                FileError::Package(typst::diag::PackageError::NotFound(spec.clone()))
            })?,
        };

        let realized = id
            .vpath()
            .realize(&base)
            .map_err(|_| FileError::AccessDenied)?;

        let canon = std::fs::canonicalize(&realized).map_err(|err| match err.kind() {
            std::io::ErrorKind::NotFound => FileError::NotFound(realized.clone()),
            std::io::ErrorKind::PermissionDenied => FileError::AccessDenied,
            _ => FileError::Other(Some(err.to_string().into())),
        })?;

        // Enforce strict root confinement (blocks `..` and symlinks pointing outside root).
        if !canon.starts_with(&base) {
            return Err(FileError::AccessDenied);
        }

        Ok(canon)
    }

    fn find_local_package_dir(&self, spec: &PackageSpec) -> Option<PathBuf> {
        find_local_package_dir_in(&self.shared.package_roots, spec)
    }

    fn read_disk_bytes(&self, id: FileId) -> FileResult<Bytes> {
        let path = self.resolve_real_path(id)?;
        let data = std::fs::read(&path).map_err(|err| FileError::from_io(err, &path))?;
        Ok(Bytes::new(data))
    }
}

impl World for MathpeekWorld<'_> {
    fn library(&self) -> &LazyHash<Library> {
        &self.shared.library
    }

    fn book(&self) -> &LazyHash<FontBook> {
        &self.shared.book
    }

    fn main(&self) -> FileId {
        self.shared.main_id
    }

    fn source(&self, id: FileId) -> FileResult<Source> {
        if id == self.shared.main_id {
            return Ok(self.main.clone());
        }
        if let Some(src) = self.shared.mitex_sources.get(&id) {
            return Ok(src.clone());
        }
        // Never hold the cache lock across disk I/O: `World` may be queried from
        // several threads (typst requires `Send + Sync`).
        if let Some(cached) = lock_cache(&self.source_cache).get(&id) {
            return cached.clone();
        }

        let res = self.read_disk_bytes(id).and_then(|bytes| {
            let text = std::str::from_utf8(bytes.as_slice()).map_err(|_| FileError::InvalidUtf8)?;
            Ok(Source::new(id, text.to_string()))
        });
        lock_cache(&self.source_cache).insert(id, res.clone());
        res
    }

    fn file(&self, id: FileId) -> FileResult<Bytes> {
        if id == self.shared.main_id {
            return Ok(Bytes::from_string(self.main.text().to_string()));
        }
        if id == self.shared.latex_expr_id
            && let Some(ref expr) = self.latex_expr
        {
            return Ok(expr.clone());
        }
        if let Some(bytes) = self.shared.mitex_bytes.get(&id) {
            return Ok(bytes.clone());
        }
        if let Some(cached) = lock_cache(&self.file_cache).get(&id) {
            return cached.clone();
        }

        let res = self.read_disk_bytes(id);
        lock_cache(&self.file_cache).insert(id, res.clone());
        res
    }

    fn font(&self, index: usize) -> Option<Font> {
        self.shared.fonts.get(index).cloned()
    }

    fn today(&self, _offset: Option<Duration>) -> Option<Datetime> {
        Datetime::from_ymd(2026, 1, 1)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn blocks_path_escape_outside_root() {
        assert!(VirtualPath::new("/../DESIGN.md").is_err());

        let shared = SharedAssets::load();
        let src_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("src");
        let world = MathpeekWorld::new(
            &shared,
            String::new(),
            None,
            Some(src_dir.to_str().unwrap()),
        );

        let missing_id = project_file_id("/nonexistent.typ");
        assert!(world.file(missing_id).is_err());

        // Also verify canonicalization check blocks a file outside `root` even without `..`
        let target_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("target");
        let _ = std::fs::create_dir_all(&target_dir);
        let link_path = target_dir.join("test_escape_link.txt");
        let _ = std::fs::remove_file(&link_path);
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(
                PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("Cargo.toml"),
                &link_path,
            )
            .unwrap();
            let world_target = MathpeekWorld::new(
                &shared,
                String::new(),
                None,
                Some(target_dir.to_str().unwrap()),
            );
            let link_id = project_file_id("/test_escape_link.txt");
            let res = world_target.file(link_id);
            let _ = std::fs::remove_file(&link_path);
            assert!(matches!(res, Err(FileError::AccessDenied)));
        }
    }

    #[test]
    fn loads_embedded_fonts_and_mitex_specs() {
        let shared = SharedAssets::load();
        assert!(!shared.fonts.is_empty());
        let world = MathpeekWorld::new(&shared, String::new(), None, None);
        let mod_id = project_file_id(MITEX_MOD_VPATH);
        assert!(world.source(mod_id).is_ok());
    }

    #[test]
    fn world_is_send_and_sync() {
        fn assert_send_sync<T: Send + Sync>() {}
        // `typst::World` requires `Send + Sync`; the caches must provide that
        // structurally instead of relying on `unsafe impl Sync`.
        assert_send_sync::<MathpeekWorld<'static>>();
    }

    fn package_test_root(name: &str) -> PathBuf {
        let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("target")
            .join("package_dir_tests")
            .join(name);
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn spec(namespace: &str, name: &str, version: &str) -> PackageSpec {
        format!("@{namespace}/{name}:{version}")
            .parse()
            .expect("valid package spec")
    }

    #[cfg(unix)]
    #[test]
    fn finds_package_dir_through_symlinked_root() {
        let root = package_test_root("symlinked_root");
        let real = root.join("real_packages");
        let pkg = real.join("preview").join("foo").join("0.1.0");
        std::fs::create_dir_all(&pkg).unwrap();

        let linked = root.join("packages");
        std::os::unix::fs::symlink(&real, &linked).unwrap();

        assert_eq!(
            find_local_package_dir_in(&[linked], &spec("preview", "foo", "0.1.0")),
            Some(std::fs::canonicalize(&pkg).unwrap())
        );

        let _ = std::fs::remove_dir_all(&root);
    }

    #[cfg(unix)]
    #[test]
    fn rejects_package_dir_symlink_escaping_root() {
        let root = package_test_root("escape");
        let outside = root.join("outside");
        std::fs::create_dir_all(&outside).unwrap();
        std::fs::write(outside.join("secret.typ"), "#let x = 1").unwrap();

        let packages = root.join("packages");
        std::fs::create_dir_all(packages.join("preview").join("foo")).unwrap();
        std::os::unix::fs::symlink(&outside, packages.join("preview").join("foo").join("0.1.0"))
            .unwrap();

        // The package directory resolves outside the package root, so it must be refused.
        assert_eq!(
            find_local_package_dir_in(
                std::slice::from_ref(&packages),
                &spec("preview", "foo", "0.1.0")
            ),
            None
        );

        // A legitimate package next to the escaping one is still discovered.
        let good = packages.join("preview").join("bar").join("0.2.0");
        std::fs::create_dir_all(&good).unwrap();
        assert_eq!(
            find_local_package_dir_in(&[packages], &spec("preview", "bar", "0.2.0")),
            Some(std::fs::canonicalize(&good).unwrap())
        );

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn missing_package_root_or_version_yields_none() {
        let root = package_test_root("missing");
        let packages = root.join("packages");
        std::fs::create_dir_all(&packages).unwrap();

        assert_eq!(
            find_local_package_dir_in(&[root.join("absent")], &spec("preview", "foo", "0.1.0")),
            None
        );
        assert_eq!(
            find_local_package_dir_in(
                std::slice::from_ref(&packages),
                &spec("preview", "foo", "0.1.0")
            ),
            None
        );

        // A regular file where the package directory should be is not accepted.
        std::fs::create_dir_all(packages.join("preview").join("foo")).unwrap();
        std::fs::write(packages.join("preview").join("foo").join("0.1.0"), "").unwrap();
        assert_eq!(
            find_local_package_dir_in(&[packages], &spec("preview", "foo", "0.1.0")),
            None
        );

        let _ = std::fs::remove_dir_all(&root);
    }
}
