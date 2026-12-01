use std::collections::{
    BTreeMap,
    HashMap,
};

use convex::Value;

/// A Convex value, in a form UniFFI can pass to Swift.
#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum FfiValue {
    Null,
    Int64 { value: i64 },
    Float64 { value: f64 },
    Boolean { value: bool },
    String { value: String },
    Bytes { value: Vec<u8> },
    Array { values: Vec<FfiValue> },
    Object { fields: HashMap<String, FfiValue> },
}

impl From<Value> for FfiValue {
    fn from(value: Value) -> Self {
        match value {
            Value::Null => Self::Null,
            Value::Int64(value) => Self::Int64 { value },
            Value::Float64(value) => Self::Float64 { value },
            Value::Boolean(value) => Self::Boolean { value },
            Value::String(value) => Self::String { value },
            Value::Bytes(value) => Self::Bytes { value },
            Value::Array(values) => Self::Array {
                values: values.into_iter().map(Self::from).collect(),
            },
            Value::Object(fields) => Self::Object {
                fields: fields
                    .into_iter()
                    .map(|(name, value)| (name, value.into()))
                    .collect(),
            },
        }
    }
}

impl From<&Value> for FfiValue {
    fn from(value: &Value) -> Self {
        value.clone().into()
    }
}

impl From<FfiValue> for Value {
    fn from(value: FfiValue) -> Self {
        match value {
            FfiValue::Null => Self::Null,
            FfiValue::Int64 { value } => Self::Int64(value),
            FfiValue::Float64 { value } => Self::Float64(value),
            FfiValue::Boolean { value } => Self::Boolean(value),
            FfiValue::String { value } => Self::String(value),
            FfiValue::Bytes { value } => Self::Bytes(value),
            FfiValue::Array { values } => {
                Self::Array(values.into_iter().map(Self::from).collect())
            },
            FfiValue::Object { fields } => Self::Object(args(fields)),
        }
    }
}

/// Converts the fields of an object, such as a function's arguments.
pub(crate) fn args(fields: HashMap<String, FfiValue>) -> BTreeMap<String, Value> {
    fields
        .into_iter()
        .map(|(name, value)| (name, value.into()))
        .collect()
}

/// Converts the fields of an object back for Swift.
pub(crate) fn ffi_args(fields: &BTreeMap<String, Value>) -> HashMap<String, FfiValue> {
    fields
        .iter()
        .map(|(name, value)| (name.clone(), value.into()))
        .collect()
}
