//! mac: `WINMAC_MTL4_ALIAS_BEFORE=1`: writes through other GPU addresses are made visible before two programs only, in
//! place of everywhere (`WINMAC_MTL4_ALIAS_VISIBILITY`, which must be `0` with it).
//!
//! The library's side: `tools/metal/bridge/alias-before.h`.

/// The programs, by shader hash: the meshlet cull (CS_BatchCullBatchCSMeshlets) and CS_PackInstances. Both reach the
/// instance counts through a view of a physical section, and the culls before them count through a raw view of all
/// geometry memory, which is another GPU address. A list, not a rule: which memory a program reaches through its
/// descriptor indices is known on the GPU only. In a build of the title with other programs nothing changes.
const PROGRAMS: [&str; 2] = ["4fb416369fc50b6e", "c1488f485ad606fb"];

/// What `WINMAC_MTL4_ALIAS_BEFORE` names: `1` is [`PROGRAMS`], else a comma-separated list of hashes; unset, empty or `0`
/// is none. None either where `WINMAC_MTL4_ALIAS_VISIBILITY` (`everywhere`) is not `0`: the barriers are everywhere then.
fn parse(value: Option<&str>, everywhere: Option<&str>) -> Vec<String> {
    if everywhere != Some("0") {
        return Vec::new();
    }
    match value.unwrap_or_default().trim() {
        "0" => Vec::new(),
        "1" => PROGRAMS.map(str::to_owned).into(),
        list => list.split(',').map(|h| h.trim().to_ascii_lowercase()).filter(|h| !h.is_empty()).collect(),
    }
}

impl super::Metal {
    /// Tells the library that `pipeline` is the compute program `hash`, if that is one of `WINMAC_MTL4_ALIAS_BEFORE`.
    pub(crate) fn alias_before(&self, hash: &str, pipeline: super::Handle) {
        static NAMED: std::sync::OnceLock<Vec<String>> = std::sync::OnceLock::new();
        let named = NAMED.get_or_init(|| {
            let [value, everywhere] =
                ["WINMAC_MTL4_ALIAS_BEFORE", "WINMAC_MTL4_ALIAS_VISIBILITY"].map(|name| std::env::var(name).ok());
            let named = parse(value.as_deref(), everywhere.as_deref());
            if !named.is_empty() {
                tracing::info!(programs = ?named, "WINMAC_MTL4_ALIAS_BEFORE: writes through other addresses are made visible before these programs only");
            } else if value.is_some_and(|v| !matches!(v.trim(), "" | "0")) {
                tracing::warn!("WINMAC_MTL4_ALIAS_BEFORE does nothing without WINMAC_MTL4_ALIAS_VISIBILITY=0");
            }
            named
        });
        // A prebuild hands out no pipeline.
        if pipeline != 0 && named.iter().any(|h| h.eq_ignore_ascii_case(hash)) {
            let mut a = super::bridge::AliasNamedArgs { pipeline, named: 0 };
            // SAFETY: the entry's struct.
            unsafe { self.bridge.call(super::bridge::Call::AliasNamed, &mut a) };
            if a.named != 0 {
                tracing::info!(hash, "WINMAC_MTL4_ALIAS_BEFORE: named to the Metal library");
            } else {
                tracing::warn!(hash, "WINMAC_MTL4_ALIAS_BEFORE: too many programs at once, this one gets no barriers");
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn programs_are_named_only_where_the_barriers_are_not_everywhere() {
        assert_eq!(parse(Some("1"), Some("0")), PROGRAMS);
        assert!(PROGRAMS.iter().all(|h| h.len() == 16 && h.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())));
        assert_eq!(parse(Some(" C1488F485AD606FB, "), Some("0")), ["c1488f485ad606fb"]);
        for off in [None, Some(""), Some("0"), Some(" , ")] {
            assert!(parse(off, Some("0")).is_empty(), "{off:?}");
        }
        for everywhere in [None, Some("1"), Some("")] {
            assert!(parse(Some("1"), everywhere).is_empty(), "{everywhere:?}");
        }
    }
}
