//! A `.env` file in the working directory: `KEY=VALUE` lines read at startup into the
//! environment, where voxl reads its settings (VOXL_PASSWORD, VOXL_TLS_DIR and the rest).
//! A variable already set in the environment keeps its value. Values are never logged.

use std::path::Path;

/// Reads `path` into the environment and returns how many variables it set. A missing file
/// sets none.
pub fn load(path: &Path) -> usize {
    let Ok(text) = std::fs::read_to_string(path) else {
        return 0;
    };
    let mut set = 0;
    for (key, value) in parse(&text) {
        if std::env::var_os(&key).is_none() {
            std::env::set_var(&key, value);
            set += 1;
        }
    }
    set
}

/// The `(key, value)` pairs in `text`, in order. Blank lines and `#` comments are skipped,
/// and a leading `export ` is allowed. A value may be in single or double quotes; unquoted,
/// a ` #` starts a comment. Lines that aren't `KEY=VALUE` with a valid name are ignored.
fn parse(text: &str) -> Vec<(String, String)> {
    text.lines()
        .filter_map(|line| {
            let line = line.trim();
            if line.is_empty() || line.starts_with('#') {
                return None;
            }
            let line = line.strip_prefix("export ").unwrap_or(line).trim_start();
            let (key, value) = line.split_once('=')?;
            let key = key.trim();
            let valid = key
                .chars()
                .next()
                .is_some_and(|c| c.is_ascii_alphabetic() || c == '_')
                && key.chars().all(|c| c.is_ascii_alphanumeric() || c == '_');
            if !valid {
                return None;
            }
            Some((key.to_string(), value_of(value.trim())))
        })
        .collect()
}

/// The value of one `.env` line, with its quotes removed.
fn value_of(raw: &str) -> String {
    for quote in ['"', '\''] {
        if let Some(inner) = raw
            .strip_prefix(quote)
            .and_then(|r| r.strip_suffix(quote))
            .filter(|_| raw.len() >= 2)
        {
            return if quote == '"' {
                inner
                    .replace("\\n", "\n")
                    .replace("\\\"", "\"")
                    .replace("\\\\", "\\")
            } else {
                inner.to_string()
            };
        }
    }
    // Unquoted: a comment starts at a `#` after whitespace.
    let end = raw
        .find(" #")
        .or_else(|| raw.find("\t#"))
        .unwrap_or(raw.len());
    raw[..end].trim_end().to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_keys_values_quotes_and_comments() {
        let text = "\
# a comment

VOXL_PASSWORD=secret
export VOXL_TLS_DIR=/var/lib/voxl # trailing comment
QUOTED=\"a b # not a comment\"
SINGLE='x\\y'
ESCAPED=\"line\\nnext \\\"q\\\"\"
bad key=1
1BAD=2
EMPTY=
NOEQUALS
";
        let got = parse(text);
        let pairs: Vec<(&str, &str)> = got.iter().map(|(k, v)| (k.as_str(), v.as_str())).collect();
        assert_eq!(
            pairs,
            vec![
                ("VOXL_PASSWORD", "secret"),
                ("VOXL_TLS_DIR", "/var/lib/voxl"),
                ("QUOTED", "a b # not a comment"),
                ("SINGLE", "x\\y"),
                ("ESCAPED", "line\nnext \"q\""),
                ("EMPTY", ""),
            ]
        );
    }

    #[test]
    fn a_variable_already_set_keeps_its_value() {
        let dir = std::env::temp_dir().join(format!("voxl-dotenv-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join(".env");
        std::fs::write(
            &file,
            "VOXL_DOTENV_TEST_SET=from-file\nVOXL_DOTENV_TEST_KEPT=from-file\n",
        )
        .unwrap();
        std::env::set_var("VOXL_DOTENV_TEST_KEPT", "from-env");
        assert_eq!(load(&file), 1);
        assert_eq!(std::env::var("VOXL_DOTENV_TEST_SET").unwrap(), "from-file");
        assert_eq!(std::env::var("VOXL_DOTENV_TEST_KEPT").unwrap(), "from-env");
        assert_eq!(load(&dir.join("missing.env")), 0);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
