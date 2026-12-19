use std::env;
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{anyhow, bail, Context, Result};
use chrono::{DateTime, NaiveDate, NaiveDateTime};
use parquet_variant::{
    Variant, VariantBuilder, VariantDecimal16, VariantDecimal4, VariantDecimal8,
};
use parquet_variant_json::{JsonToVariant, VariantToJson};
use serde_json::{json, Value};

fn normalize_utc_rfc3339(s: &str) -> &str {
    s.strip_suffix("+00:00")
        .or_else(|| s.strip_suffix('Z'))
        .unwrap_or(s)
}

fn json_semantic_eq(actual: &Value, expected: &Value) -> bool {
    match (actual, expected) {
        (Value::Null, Value::Null) => true,
        (Value::Bool(a), Value::Bool(b)) => a == b,
        (Value::String(a), Value::String(b)) => {
            if a == b {
                return true;
            }
            if (a.ends_with("+00:00") || a.ends_with('Z'))
                && (b.ends_with("+00:00") || b.ends_with('Z'))
            {
                return normalize_utc_rfc3339(a) == normalize_utc_rfc3339(b);
            }
            false
        }
        (Value::Number(a), Value::Number(b)) => {
            if a == b {
                return true;
            }
            if let (Some(ai), Some(bi)) = (a.as_i64(), b.as_i64()) {
                return ai == bi;
            }
            if let (Some(au), Some(bu)) = (a.as_u64(), b.as_u64()) {
                return au == bu;
            }
            if let (Some(af), Some(bf)) = (a.as_f64(), b.as_f64()) {
                if af == bf {
                    return true;
                }
                let diff = (af - bf).abs();
                let scale = af.abs().max(bf.abs()).max(1.0);
                return diff <= 1e-12 * scale;
            }
            false
        }
        (Value::Array(a), Value::Array(b)) => {
            a.len() == b.len() && a.iter().zip(b.iter()).all(|(x, y)| json_semantic_eq(x, y))
        }
        (Value::Object(a), Value::Object(b)) => {
            if a.len() != b.len() {
                return false;
            }
            a.iter()
                .all(|(k, v)| b.get(k).is_some_and(|bv| json_semantic_eq(v, bv)))
        }
        _ => false,
    }
}

fn build_rust_typed_case() -> Result<(Vec<u8>, Vec<u8>, Value)> {
    let mut builder = VariantBuilder::new();
    let mut obj = builder.new_object();

    let dec4 = VariantDecimal4::try_new(12345, 2)
        .map_err(|e| anyhow!("VariantDecimal4::try_new failed: {e}"))?;
    let dec8 = VariantDecimal8::try_new(-9876543210_i64, 4)
        .map_err(|e| anyhow!("VariantDecimal8::try_new failed: {e}"))?;
    let dec16 = VariantDecimal16::try_new(1234567890123456789012_i128, 6)
        .map_err(|e| anyhow!("VariantDecimal16::try_new failed: {e}"))?;
    let date = NaiveDate::from_ymd_opt(2025, 3, 15).expect("valid date");
    let ts_utc = DateTime::from_timestamp_micros(1_742_042_096_789_012).expect("valid utc ts");
    let ts_ntz = NaiveDateTime::parse_from_str("2025-03-15T12:34:56.789012", "%Y-%m-%dT%H:%M:%S%.6f")
        .expect("valid ntz ts");
    let bin: &[u8] = &[0x00, 0x01, 0x7F, 0x80, 0xFE, 0xFF, 0x42];

    obj.insert("dec4", Variant::Decimal4(dec4));
    obj.insert("dec8", Variant::Decimal8(dec8));
    obj.insert("dec16", Variant::Decimal16(dec16));
    obj.insert("date", Variant::Date(date));
    obj.insert("ts_utc", Variant::TimestampMicros(ts_utc));
    obj.insert("ts_ntz", Variant::TimestampNtzMicros(ts_ntz));
    obj.insert("bin", Variant::Binary(bin));
    obj.finish();

    let (meta, val) = builder.finish();
    let v = Variant::try_new(&meta, &val)
        .map_err(|e| anyhow!("typed self-check try_new failed: {e}"))?
        .with_full_validation()
        .map_err(|e| anyhow!("typed self-check full validation failed: {e}"))?;
    let expected = v
        .to_json_value()
        .map_err(|e| anyhow!("typed self-check to_json_value failed: {e}"))?;
    Ok((meta, val, expected))
}

fn rust_json_variant_cases() -> Vec<(&'static str, Value)> {
    let mut wide_obj = serde_json::Map::new();
    for i in 0..300 {
        wide_obj.insert(
            format!("k_{i:03}"),
            if i % 3 == 0 {
                json!(i)
            } else if i % 3 == 1 {
                json!(format!("val_{i:03}"))
            } else {
                json!(i % 2 == 0)
            },
        );
    }

    let large_arr: Vec<Value> = (0..300).map(|i| json!(i)).collect();

    vec![
        (
            "01_primitives",
            json!({
                "null_v": null,
                "bool_t": true,
                "bool_f": false,
                "i8": 42,
                "i16": 12000,
                "i32": -999999,
                "neg_i64": -1234567890123_i64,
                "zero": 0,
                "dbl": 3.141592653589793_f64
            }),
        ),
        (
            "02_strings_unicode",
            json!({
                "empty": "",
                "short": "hello",
                "boundary_63": "a".repeat(63),
                "boundary_64": "b".repeat(64),
                "long": "x".repeat(512),
                "unicode": "héllo 🚀 世界"
            }),
        ),
        (
            "03_nested_objects",
            json!({
                "level1": {
                    "level2": {
                        "level3": {
                            "flag": true,
                            "count": 99,
                            "empty_obj": {}
                        },
                        "tag": "deep"
                    },
                    "ratio": 0.25
                },
                "top": "root"
            }),
        ),
        (
            "04_arrays",
            json!({
                "empty": [],
                "ints": [1, 2, 3, -4, 500000],
                "mixed": [null, true, false, 1, -2.5, "abc", {"k": "v"}, [10, 20]],
                "large_300": large_arr
            }),
        ),
        (
            "06_nulls",
            json!({
                "a": null,
                "b": null,
                "nested": {"c": null, "d": [null, null]},
                "present": "ok"
            }),
        ),
        (
            "07_otel_span_attrs",
            json!({
                "http": {
                    "method": "POST",
                    "route": "/api/v1/query",
                    "status_code": 200,
                    "response_bytes": 48291
                },
                "service": {
                    "name": "querious-gateway",
                    "version": "0.9.0",
                    "instance_id": "gw-us-east-1a-04"
                },
                "tags": ["prod", "us-east", "tier-1"],
                "sampled": true,
                "error": null
            }),
        ),
        ("08_wide_object_300_keys", Value::Object(wide_obj)),
    ]
}

fn verify_typed_crystal_case(variant: &Variant<'_, '_>) -> Result<()> {
    let obj = variant
        .as_object()
        .ok_or_else(|| anyhow!("05_typed_primitives: expected Variant::Object"))?;

    match obj.get("dec4") {
        Some(Variant::Decimal4(d)) if d.integer() == 12345 && d.scale() == 2 => {}
        other => bail!("05_typed_primitives.dec4 mismatch: {other:?}"),
    }
    match obj.get("dec8") {
        Some(Variant::Decimal8(d)) if d.integer() == -9876543210_i64 && d.scale() == 4 => {}
        other => bail!("05_typed_primitives.dec8 mismatch: {other:?}"),
    }
    match obj.get("dec16") {
        Some(Variant::Decimal16(d))
            if d.integer() == 1234567890123456789012_i128 && d.scale() == 6 => {}
        other => bail!("05_typed_primitives.dec16 mismatch: {other:?}"),
    }
    match obj.get("date") {
        Some(Variant::Date(d)) if d == NaiveDate::from_ymd_opt(2025, 3, 15).unwrap() => {}
        other => bail!("05_typed_primitives.date mismatch: {other:?}"),
    }
    match obj.get("ts_utc") {
        Some(Variant::TimestampMicros(ts))
            if ts.timestamp_micros() == 1_742_042_096_789_012 => {}
        other => bail!("05_typed_primitives.ts_utc mismatch: {other:?}"),
    }
    match obj.get("ts_ntz") {
        Some(Variant::TimestampNtzMicros(ts))
            if ts.and_utc().timestamp_micros() == 1_742_042_096_789_012 => {}
        other => bail!("05_typed_primitives.ts_ntz mismatch: {other:?}"),
    }
    match obj.get("bin") {
        Some(Variant::Binary(b)) if b == [0x00, 0x01, 0x7F, 0x80, 0xFE, 0xFF, 0x42] => {}
        other => bail!("05_typed_primitives.bin mismatch: {other:?}"),
    }
    Ok(())
}

fn collect_crystal_stems(dir: &Path) -> Result<Vec<String>> {
    if !dir.exists() {
        return Ok(Vec::new());
    }
    let mut stems = Vec::new();
    for entry in fs::read_dir(dir).with_context(|| format!("reading {}", dir.display()))? {
        let entry = entry?;
        let path = entry.path();
        if let Some(name) = path.file_name().and_then(|s| s.to_str()) {
            if let Some(stem) = name.strip_suffix(".meta.bin") {
                stems.push(stem.to_string());
            }
        }
    }
    stems.sort();
    Ok(stems)
}

fn run_validate_variant(crystal_dir: &Path, rust_out_dir: &Path) -> Result<()> {
    fs::create_dir_all(rust_out_dir)
        .with_context(|| format!("creating {}", rust_out_dir.display()))?;

    // 1. Write 8 rich Rust Variant cases (7 JSON + 1 typed decimals/dates/timestamps/binary)
    let mut written_cases = Vec::new();
    for (name, val) in &rust_json_variant_cases() {
        let json_str = serde_json::to_string(val)?;
        let mut builder = VariantBuilder::new();
        builder
            .append_json(&json_str)
            .map_err(|e| anyhow!("parquet-variant-json failed on case {name}: {e}"))?;
        let (meta, value) = builder.finish();

        let v = Variant::try_new(&meta, &value)
            .map_err(|e| anyhow!("self-check try_new failed on {name}: {e}"))?
            .with_full_validation()
            .map_err(|e| anyhow!("self-check full validation failed on {name}: {e}"))?;
        let rt_val = v
            .to_json_value()
            .map_err(|e| anyhow!("self-check to_json_value failed on {name}: {e}"))?;
        if !json_semantic_eq(&rt_val, val) {
            bail!("Rust self-check JSON mismatch on {name}");
        }

        fs::write(rust_out_dir.join(format!("{name}.meta.bin")), &meta)?;
        fs::write(rust_out_dir.join(format!("{name}.val.bin")), &value)?;
        fs::write(
            rust_out_dir.join(format!("{name}.expected.json")),
            serde_json::to_string_pretty(val)?,
        )?;
        written_cases.push(json!({
            "name": name,
            "meta_bytes": meta.len(),
            "val_bytes": value.len()
        }));
    }

    let (typed_meta, typed_val, typed_expected) = build_rust_typed_case()?;
    fs::write(
        rust_out_dir.join("05_typed_primitives.meta.bin"),
        &typed_meta,
    )?;
    fs::write(rust_out_dir.join("05_typed_primitives.val.bin"), &typed_val)?;
    fs::write(
        rust_out_dir.join("05_typed_primitives.expected.json"),
        serde_json::to_string_pretty(&typed_expected)?,
    )?;
    written_cases.push(json!({
        "name": "05_typed_primitives",
        "meta_bytes": typed_meta.len(),
        "val_bytes": typed_val.len()
    }));

    // 2. Decode & verify every Crystal-produced Variant case with .with_full_validation()
    let mut verified_cases = Vec::new();
    let mut failures = Vec::new();

    if crystal_dir != Path::new("-") {
        let stems = collect_crystal_stems(crystal_dir)?;
        for stem in stems {
            let meta_path: PathBuf = crystal_dir.join(format!("{stem}.meta.bin"));
            let val_path: PathBuf = crystal_dir.join(format!("{stem}.val.bin"));
            let exp_path: PathBuf = crystal_dir.join(format!("{stem}.expected.json"));

            let meta = fs::read(&meta_path)
                .with_context(|| format!("reading {}", meta_path.display()))?;
            let val =
                fs::read(&val_path).with_context(|| format!("reading {}", val_path.display()))?;
            let exp_str = fs::read_to_string(&exp_path)
                .with_context(|| format!("reading {}", exp_path.display()))?;
            let expected: Value = serde_json::from_str(&exp_str)
                .with_context(|| format!("parsing {}", exp_path.display()))?;

            match Variant::try_new(&meta, &val).and_then(|v| v.with_full_validation()) {
                Ok(variant) => {
                    if stem == "05_typed_primitives" {
                        if let Err(e) = verify_typed_crystal_case(&variant) {
                            failures.push(format!("{e:#}"));
                            continue;
                        }
                    }
                    match variant.to_json_value() {
                        Ok(actual) => {
                            if json_semantic_eq(&actual, &expected) {
                                verified_cases.push(json!({
                                    "name": stem,
                                    "ok": true,
                                    "meta_bytes": meta.len(),
                                    "val_bytes": val.len()
                                }));
                            } else {
                                failures.push(format!(
                                    "{stem}: JSON mismatch\n  expected: {expected}\n  actual:   {actual}"
                                ));
                            }
                        }
                        Err(e) => failures.push(format!("{stem}: variant_to_json failed: {e}")),
                    }
                }
                Err(e) => failures.push(format!("{stem}: Variant::try_new/validation failed: {e}")),
            }
        }
    }

    let report = json!({
        "command": "validate-variant",
        "status": if failures.is_empty() { "ok" } else { "failed" },
        "crystal_verified": verified_cases.len(),
        "crystal_cases": verified_cases,
        "rust_written": written_cases.len(),
        "rust_cases": written_cases,
        "failures": failures,
    });
    println!("{}", serde_json::to_string_pretty(&report)?);

    if !failures.is_empty() {
        bail!(
            "validate-variant failed with {} error(s): {}",
            failures.len(),
            failures.join("; ")
        );
    }
    Ok(())
}

fn main() -> Result<()> {
    let args: Vec<String> = env::args().collect();
    if args.len() < 3 {
        bail!("usage: variant_interop_rs <crystal_dir> <rust_out_dir>");
    }
    run_validate_variant(&PathBuf::from(&args[1]), &PathBuf::from(&args[2]))
}
