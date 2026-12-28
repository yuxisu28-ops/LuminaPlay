//! Binary-safe bridge values (`WireValue`) supporting JSON primitives + `Uint8Array`
//! without colliding with ordinary user objects, bounded by depth and byte budget.

use crate::error::{OvpError, Result};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Number, Value};
use std::collections::BTreeMap;

pub const MAX_WIRE_DEPTH: usize = 32;
pub const MAX_WIRE_BYTES: usize = 8 * 1024 * 1024;

/// Tagged bridge value used across JS <-> Rust boundaries.
/// Plain JSON objects are serialized under `Object`, while binary buffers use
/// `Bytes`, eliminating any key-name collision with user data.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "t", content = "v", rename_all = "lowercase")]
pub enum WireValue {
    Null,
    Bool(bool),
    Number(f64),
    String(String),
    Bytes(Vec<u8>),
    Array(Vec<WireValue>),
    Object(BTreeMap<String, WireValue>),
}

impl WireValue {
    pub fn from_json(value: Value) -> Result<Self> {
        let mut budget = MAX_WIRE_BYTES;
        Self::from_json_inner(value, 0, &mut budget)
    }

    fn from_json_inner(value: Value, depth: usize, budget: &mut usize) -> Result<Self> {
        if depth > MAX_WIRE_DEPTH {
            return Err(OvpError::invalid("bridge value exceeds maximum nesting depth"));
        }
        match value {
            Value::Null => Ok(Self::Null),
            Value::Bool(b) => Ok(Self::Bool(b)),
            Value::Number(n) => {
                let f = n
                    .as_f64()
                    .filter(|v| v.is_finite())
                    .ok_or_else(|| OvpError::invalid("non-finite number in bridge value"))?;
                Ok(Self::Number(f))
            }
            Value::String(s) => {
                consume_budget(budget, s.len())?;
                Ok(Self::String(s))
            }
            Value::Array(arr) => {
                let mut out = Vec::with_capacity(arr.len());
                for item in arr {
                    out.push(Self::from_json_inner(item, depth + 1, budget)?);
                }
                Ok(Self::Array(out))
            }
            Value::Object(map) => {
                let mut out = BTreeMap::new();
                for (k, v) in map {
                    consume_budget(budget, k.len())?;
                    out.insert(k, Self::from_json_inner(v, depth + 1, budget)?);
                }
                Ok(Self::Object(out))
            }
        }
    }

    /// Validates nesting depth, finite numbers, and total payload byte budget.
    pub fn validate(&self, max_bytes: usize) -> Result<()> {
        let mut budget = max_bytes;
        self.validate_inner(0, &mut budget)
    }

    fn validate_inner(&self, depth: usize, budget: &mut usize) -> Result<()> {
        if depth > MAX_WIRE_DEPTH {
            return Err(OvpError::invalid("bridge value exceeds maximum nesting depth"));
        }
        match self {
            Self::Null | Self::Bool(_) => Ok(()),
            Self::Number(n) => {
                if !n.is_finite() {
                    return Err(OvpError::invalid("non-finite number in bridge value"));
                }
                consume_budget(budget, 8)
            }
            Self::String(s) => consume_budget(budget, s.len()),
            Self::Bytes(b) => consume_budget(budget, b.len()),
            Self::Array(items) => {
                for item in items {
                    item.validate_inner(depth + 1, budget)?;
                }
                Ok(())
            }
            Self::Object(map) => {
                for (k, v) in map {
                    consume_budget(budget, k.len())?;
                    v.validate_inner(depth + 1, budget)?;
                }
                Ok(())
            }
        }
    }

    /// Converts a non-binary `WireValue` back into standard `serde_json::Value`.
    pub fn into_json(self) -> Result<Value> {
        match self {
            Self::Null => Ok(Value::Null),
            Self::Bool(b) => Ok(Value::Bool(b)),
            Self::Number(n) => {
                if n.fract() == 0.0 && n >= i64::MIN as f64 && n <= i64::MAX as f64 {
                    Ok(Value::Number(Number::from(n as i64)))
                } else {
                    Number::from_f64(n)
                        .map(Value::Number)
                        .ok_or_else(|| OvpError::invalid("non-finite number cannot convert to JSON"))
                }
            }
            Self::String(s) => Ok(Value::String(s)),
            Self::Bytes(_) => Err(OvpError::invalid(
                "binary Uint8Array cannot be silently coerced into JSON",
            )),
            Self::Array(items) => {
                let mut out = Vec::with_capacity(items.len());
                for item in items {
                    out.push(item.into_json()?);
                }
                Ok(Value::Array(out))
            }
            Self::Object(map) => {
                let mut out = Map::with_capacity(map.len());
                for (k, v) in map {
                    out.insert(k, v.into_json()?);
                }
                Ok(Value::Object(out))
            }
        }
    }
}

fn consume_budget(remaining: &mut usize, cost: usize) -> Result<()> {
    if cost > *remaining {
        return Err(OvpError::invalid("bridge payload exceeds maximum byte budget"));
    }
    *remaining -= cost;
    Ok(())
}
