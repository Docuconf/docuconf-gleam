//// Typed configuration contracts for Gleam applications.
////
//// Declare every environment variable and file your app reads with typed
//// builders, one `use` line each, then build your config from the values:
////
//// ```gleam
//// pub type Config {
////   Config(port: Int, database_url: Secret(String), timeout: Duration)
//// }
////
//// pub fn spec() -> docuconf.Spec(Config) {
////   use port <- docuconf.env(
////     docuconf.int("PORT", "HTTP listen port")
////     |> docuconf.min_int(1)
////     |> docuconf.max_int(65_535)
////     |> docuconf.default(8080),
////   )
////   use database_url <- docuconf.env(
////     docuconf.url("DATABASE_URL", "Primary Postgres connection string")
////     |> docuconf.schemes(["postgres"])
////     |> docuconf.secret
////     |> docuconf.required,
////   )
////   use timeout <- docuconf.env(
////     docuconf.duration("REQUEST_TIMEOUT", "Upstream request timeout")
////     |> docuconf.default(duration.seconds(30)),
////   )
////   use v <- docuconf.build
////   Config(port: port(v), database_url: database_url(v), timeout: timeout(v))
//// }
//// ```
////
//// Each `use` line binds a *handle*, not a value: `port` is a
//// `fn(Values) -> Int`. The values only exist inside `build`, which docuconf
//// calls once, after every input has loaded and passed its checks. So the
//// declaration is the same whatever the environment holds, the exported
//// contract always lists every input, and your code never sees a
//// placeholder value.
////
//// `load_or_exit(spec())` reads the process environment (through `envoy`)
//// and the declared files, and returns the typed value, or prints every
//// problem found and exits with status 1. `load_with` returns a `Result`
//// instead. `write_contract(spec(), name: "orders", to: "contract.cue")`
//// writes the `contract.cue` the platform validates before deploying.

import docuconf/duration.{type Duration}
import docuconf/internal/cue
import docuconf/internal/exact_int.{type ExactInt, Big, Small}
import docuconf/internal/meta.{
  type FileMeta, type Meta, type VarMeta, FileInput, FileMeta, VarInput, VarMeta,
}
import docuconf/internal/re2
import docuconf/internal/toml
import docuconf/internal/yaml
import docuconf/json.{type Json}
import envoy
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode.{type Decoder}
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string

// ---- errors -----------------------------------------------------------------

/// The stable error codes of SPEC §11.2 item 5.
pub type Code {
  MissingRequired
  InvalidType
  OutOfRange
  PatternMismatch
  NotInEnum
  InvalidScheme
  TooFewItems
  TooManyItems
  FileMissing
  FileUnreadable
  FileTooLarge
  FileMalformed
  SchemaMismatch
  CertificateInvalid
  CertificateExpiring
  CertificateNameMismatch
  KeyMismatch
  KeystoreUnreadable
}

/// The code as the specification writes it, such as `"missing_required"`.
pub fn code_to_string(code: Code) -> String {
  case code {
    MissingRequired -> "missing_required"
    InvalidType -> "invalid_type"
    OutOfRange -> "out_of_range"
    PatternMismatch -> "pattern_mismatch"
    NotInEnum -> "not_in_enum"
    InvalidScheme -> "invalid_scheme"
    TooFewItems -> "too_few_items"
    TooManyItems -> "too_many_items"
    FileMissing -> "file_missing"
    FileUnreadable -> "file_unreadable"
    FileTooLarge -> "file_too_large"
    FileMalformed -> "file_malformed"
    SchemaMismatch -> "schema_mismatch"
    CertificateInvalid -> "certificate_invalid"
    CertificateExpiring -> "certificate_expiring"
    CertificateNameMismatch -> "certificate_name_mismatch"
    KeyMismatch -> "key_mismatch"
    KeystoreUnreadable -> "keystore_unreadable"
  }
}

fn code_from_string(s: String) -> Code {
  case s {
    "key_mismatch" -> KeyMismatch
    "certificate_expiring" -> CertificateExpiring
    "certificate_name_mismatch" -> CertificateNameMismatch
    "file_malformed" -> FileMalformed
    _ -> CertificateInvalid
  }
}

/// Whether a violation is about an environment variable or a file input.
pub type InputKind {
  VarKind
  FileKind
}

/// One problem found at boot. `message` never contains a secret value.
pub type Violation {
  Violation(input: String, kind: InputKind, code: Code, message: String)
}

/// What `load_with`, `contract` and `write_contract` return on failure.
/// `describe` formats any of them for a log.
pub type Error {
  /// The declaration itself is invalid (SPEC §11.2 item 2). Each problem
  /// names the variable or file input and says what to change.
  InvalidDeclaration(problems: List(String))
  /// The environment or a file input is invalid; every problem is listed.
  InvalidConfig(violations: List(Violation))
  /// `write_contract` could not write the file. `reason` is the system's
  /// error code, such as `enoent`.
  WriteFailed(path: String, reason: String)
}

/// Formats an error for logs: one line per problem.
pub fn describe(error: Error) -> String {
  case error {
    InvalidDeclaration(problems) ->
      "docuconf: invalid declaration:\n"
      <> string.join(list.map(problems, fn(p) { "  - " <> p }), "\n")
    InvalidConfig(vs) -> {
      let n = list.length(vs)
      "docuconf: "
      <> int.to_string(n)
      <> " configuration problem"
      <> case n {
        1 -> ""
        _ -> "s"
      }
      <> ":\n"
      <> string.join(
        list.map(vs, fn(v) {
          "  - "
          <> v.input
          <> " ["
          <> code_to_string(v.code)
          <> "]: "
          <> v.message
        }),
        "\n",
      )
    }
    WriteFailed(path, reason) ->
      "docuconf: cannot write "
      <> path
      <> ": "
      <> reason
      <> case reason {
        "enoent" -> " (does the directory exist?)"
        _ -> ""
      }
  }
}

// ---- secrets ----------------------------------------------------------------

/// A value declared `secret` (or a file declared `secret_file`). It prints
/// as `Secret(//fn() { ... })` with `string.inspect`, `echo` and in crash
/// reports, so the value never ends up in a log by accident. Read it with
/// `reveal`.
///
/// Two secrets never compare equal with `==`; compare what `reveal`
/// returns.
pub opaque type Secret(a) {
  // The value is held in a closure: printers show a function, never what it
  // captured.
  Secret(fn() -> a)
}

/// The value inside a secret.
pub fn reveal(secret: Secret(a)) -> a {
  let Secret(value) = secret
  value()
}

/// Transforms the value inside a secret, keeping it secret.
pub fn map_secret(secret: Secret(a), with f: fn(a) -> b) -> Secret(b) {
  Secret(fn() { f(reveal(secret)) })
}

fn conceal(value: a) -> Secret(a) {
  Secret(fn() { value })
}

type Problem =
  #(Code, String)

// ---- variables ------------------------------------------------------------

/// A variable being declared. Add constraints, then finish it with
/// `required`, `optional` or `default` to get a `Var` for `env`.
///
/// If the compiler says it expected `Var(a)` but found `VarBuilder(a)`, the
/// variable is not finished: end it with `required`, `optional` or
/// `default`.
pub opaque type VarBuilder(a) {
  VarBuilder(
    meta: VarMeta,
    parse: fn(String) -> Result(a, Problem),
    /// Parses the items of an `indexed` list (NAME__0, NAME__1, ...).
    parse_items: Option(fn(List(String)) -> Result(a, Problem)),
    check: fn(a) -> Result(Nil, Problem),
    encode: fn(a) -> Json,
  )
}

/// A declared variable, ready for `env`.
pub opaque type Var(a) {
  Var(meta: VarMeta, read: fn(Option(Raw)) -> Result(a, Problem))
}

// What the environment holds for a variable: one value, or the items of an
// indexed list.
type Raw {
  Text(String)
  Items(List(String))
}

/// Transforms a declared variable's value, for example to wrap it in a type
/// of your own. The variable and its contract entry are unchanged.
///
/// `f` only ever runs on a value that was read and passed every check, at
/// load time; it never runs while exporting the contract.
pub fn map(var: Var(a), with f: fn(a) -> b) -> Var(b) {
  Var(meta: var.meta, read: fn(raw) { result.map(var.read(raw), f) })
}

/// Transforms a declared variable's value with a function that can reject
/// it, for example to parse it into a type of your own:
///
/// ```gleam
/// docuconf.url("DATABASE_URL", "Postgres connection string")
/// |> docuconf.required
/// |> docuconf.try_map(fn(s) {
///   uri.parse(s) |> result.replace_error("is not a parseable URI")
/// })
/// ```
///
/// An `Error(message)` is reported like any other problem, as
/// `DATABASE_URL [invalid_type]: is not a parseable URI`. `f` only runs on a
/// value that was read and passed every check. For a secret variable the
/// message is withheld when it contains any part of the value.
pub fn try_map(var: Var(a), with f: fn(a) -> Result(b, String)) -> Var(b) {
  let secret = var.meta.secret
  Var(meta: var.meta, read: fn(raw) {
    case var.read(raw) {
      Error(e) -> Error(e)
      Ok(v) ->
        case f(v) {
          Ok(w) -> Ok(w)
          Error(msg) -> Error(#(InvalidType, safe_message(secret, raw, msg)))
        }
    }
  })
}

// The message of a user-written check on a secret: withheld when any four
// consecutive characters of the raw value (or the whole of a shorter value)
// appear in it.
fn safe_message(secret: Bool, raw: Option(Raw), msg: String) -> String {
  let values = case raw {
    Some(Text(s)) -> [s]
    Some(Items(items)) -> items
    None -> []
  }
  case secret && list.any(values, overlaps(_, msg)) {
    True ->
      "was rejected by the app's check (its message is withheld because it contains part of the secret value)"
    False -> msg
  }
}

fn overlaps(value: String, msg: String) -> Bool {
  let chars = string.to_graphemes(value)
  case list.length(chars) <= 4 {
    True -> value != "" && string.contains(msg, value)
    False ->
      list.window(chars, 4)
      |> list.any(fn(w) { string.contains(msg, string.concat(w)) })
  }
}

fn builder(
  name: String,
  type_: String,
  description: String,
  parse: fn(String) -> Result(a, Problem),
  encode: fn(a) -> Json,
) -> VarBuilder(a) {
  VarBuilder(
    meta: VarMeta(
      name:,
      type_:,
      description:,
      details: None,
      required: False,
      secret: False,
      group: None,
      examples: [],
      config_key: None,
      deprecated: None,
      replaced_by: None,
      fields: [],
      default: None,
      flag_warning: True,
      problems: [],
    ),
    parse:,
    parse_items: None,
    check: fn(_) { Ok(Nil) },
    encode:,
  )
}

/// A string. An empty value is present (and fails `min_length` if set).
pub fn string(name: String, description: String) -> VarBuilder(String) {
  builder(name, "string", description, Ok, json.String)
}

/// A 64-bit integer, written `^[+-]?[0-9]+$` and read as base 10: `007` is 7,
/// and `0x10`, `1_000` and `1e3` are `invalid_type` (SPEC §5).
///
/// On the JavaScript target an `Int` is a number, exact only within
/// ±(2^53 − 1). There the variable always exports `min` and `max` within
/// that range (SPEC §5), so the platform never accepts a value the app
/// cannot hold: `-9007199254740991` and `9007199254740991` unless
/// `min_int`/`max_int` narrow them, and wider bounds are declaration errors.
pub fn int(name: String, description: String) -> VarBuilder(Int) {
  let b = builder(name, "int", description, parse_int, json.Int)
  case int_limits() {
    Error(Nil) -> b
    Ok(#(lo, hi)) ->
      b
      |> set_field("min", json.Int(lo))
      |> set_field("max", json.Int(hi))
      |> add_check(fn(v) { bound(v < lo || v > hi, outside_safe_range) })
  }
}

const outside_safe_range = "is outside ±9007199254740991, the integers the JavaScript target holds exactly"

// The integer range the target holds exactly: Error(Nil) on Erlang (any
// 64-bit integer), ±(2^53 - 1) on JavaScript.
@external(erlang, "docuconf_ffi", "int_limits")
@external(javascript, "./docuconf_ffi.mjs", "int_limits")
fn int_limits() -> Result(#(Int, Int), Nil)

fn within_limits(b: VarBuilder(a), n: Int, what: String) -> VarBuilder(a) {
  case int_limits() {
    Ok(#(lo, hi)) if n < lo || n > hi ->
      add_problem(
        b,
        what <> " " <> int.to_string(n) <> " " <> outside_safe_range,
      )
    _ -> b
  }
}

/// A finite decimal number, written `^[+-]?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?$`
/// (SPEC §5): `.5`, `5.`, hex floats, `inf`, `NaN` and values too large for a
/// double are `invalid_type`.
pub fn float(name: String, description: String) -> VarBuilder(Float) {
  builder(name, "float", description, parse_float, json.Float)
}

/// `true` or `false`, in any case (`TRUE`, `False`), and nothing else: not
/// `1`, `yes` or `on` (SPEC §5).
pub fn bool(name: String, description: String) -> VarBuilder(Bool) {
  builder(
    name,
    "bool",
    description,
    fn(s) {
      case string.lowercase(s) {
        "true" -> Ok(True)
        "false" -> Ok(False)
        _ -> Error(#(InvalidType, "is not true or false"))
      }
    },
    json.Bool,
  )
}

/// A Go-syntax duration such as `1m30s` (the `go` encoding).
pub fn duration(name: String, description: String) -> VarBuilder(Duration) {
  duration_with(name, description, encoding: Go)
}

/// How a duration is written in the environment (SPEC §5).
pub type DurationEncoding {
  /// Go syntax: `1m30s`.
  Go
  /// ISO 8601: `PT90S`.
  Iso8601
  /// A decimal number of seconds: `90`, `0.25`.
  Seconds
  /// .NET `TimeSpan`: `00:01:30`, `1.02:03:04.5`.
  Timespan
}

/// A duration in the given wire encoding. Bounds and defaults are
/// `Duration` values whatever the encoding, and the contract records the
/// encoding so the platform renders values the way the app parses them.
pub fn duration_with(
  name: String,
  description: String,
  encoding encoding: DurationEncoding,
) -> VarBuilder(Duration) {
  let #(id, parse, hint) = case encoding {
    Go -> #("go", duration.parse, "a Go duration such as 1m30s")
    Iso8601 -> #(
      "iso8601",
      duration.parse_iso8601,
      "an ISO 8601 duration such as PT30S",
    )
    Seconds -> #(
      "seconds",
      duration.parse_seconds,
      "a number of seconds such as 90 or 1.5",
    )
    Timespan -> #(
      "timespan",
      duration.parse_timespan,
      "a [d.]hh:mm:ss[.fff] duration such as 00:01:30",
    )
  }
  let b =
    builder(
      name,
      "duration",
      description,
      fn(s) {
        case parse(s), encoding, duration.parse(s) {
          Ok(d), _, _ -> Ok(d)
          // A Go-style value where another encoding is expected: say so.
          Error(Nil), Iso8601, Ok(_)
          | Error(Nil), Seconds, Ok(_)
          | Error(Nil), Timespan, Ok(_)
          ->
            Error(#(
              InvalidType,
              "is not "
                <> hint
                <> "; it looks like a Go duration (such as 30s), but this variable is read as "
                <> id,
            ))
          Error(Nil), _, _ -> Error(#(InvalidType, "is not " <> hint))
        }
      },
      fn(d) { json.String(duration.to_string(d)) },
    )
  set_field(b, "encoding", json.String(id))
}

/// A URL with a `scheme://`.
pub fn url(name: String, description: String) -> VarBuilder(String) {
  builder(
    name,
    "url",
    description,
    fn(s) {
      case is_url(s) {
        True -> Ok(s)
        False -> Error(#(InvalidType, "is not a URL with a scheme://"))
      }
    },
    json.String,
  )
}

/// One of a fixed set of strings, each mapped to a value of your own type:
/// `enum("LOG_LEVEL", "Log level", [#("debug", Debug), #("info", Info)])`.
/// An empty `values` list, or a `default` that is not one of the values,
/// is a declaration error. `enum_name` turns a value back into its string.
pub fn enum(
  name: String,
  description: String,
  values: List(#(String, a)),
) -> VarBuilder(a) {
  let strings = list.map(values, fn(v) { v.0 })
  let not_in_enum = #(NotInEnum, "is not one of " <> string.join(strings, ", "))
  let b =
    builder(
      name,
      "enum",
      description,
      fn(s) {
        case list.key_find(values, s) {
          Ok(v) -> Ok(v)
          Error(Nil) -> Error(not_in_enum)
        }
      },
      fn(v) {
        case enum_name(values, v) {
          Ok(s) -> json.String(s)
          Error(Nil) -> json.Null
        }
      },
    )
    |> set_field("values", json.array(strings, json.String))
    |> add_check(fn(v) {
      case enum_name(values, v) {
        Ok(_) -> Ok(Nil)
        Error(Nil) -> Error(not_in_enum)
      }
    })
  case values {
    [] -> add_problem(b, "values must not be empty")
    _ -> b
  }
}

/// The string an enum value is written as: the first pair in `values`
/// whose value is `value`. Handy to log or serve an enum setting:
/// `enum_name(log_levels, config.log_level)`.
pub fn enum_name(values: List(#(String, a)), value: a) -> Result(String, Nil) {
  case list.find(values, fn(pair) { pair.1 == value }) {
    Ok(#(s, _)) -> Ok(s)
    Error(Nil) -> Error(Nil)
  }
}

/// A list of strings in the `csv` encoding, joined by `separator`
/// (usually `","`). Items are not trimmed.
pub fn string_list(
  name: String,
  description: String,
  separator separator: String,
) -> VarBuilder(List(String)) {
  string_list_with(name, description, encoding: Csv(separator))
}

/// A list of 64-bit integers in the `csv` encoding, joined by `separator`.
/// Bound each item with `item_min` and `item_max`.
///
/// On the JavaScript target the list always exports `itemMin` and `itemMax`
/// within ±(2^53 − 1), as `int` does for `min` and `max` (SPEC §5).
pub fn int_list(
  name: String,
  description: String,
  separator separator: String,
) -> VarBuilder(List(Int)) {
  int_list_with(name, description, encoding: Csv(separator))
}

/// How a list is written in the environment (SPEC §5).
pub type ListEncoding {
  /// One variable, items joined by `separator`: `a,b`.
  Csv(separator: String)
  /// One variable holding a JSON array: `["a","b"]`.
  JsonArray
  /// One variable per item: `NAME__0=a`, `NAME__1=b`. The list is set when
  /// any `NAME__<n>` is; items must run from 0 with no gap, or the variable
  /// is `invalid_type`. Other suffixes, such as `NAME__HOST`, are not items.
  Indexed
}

/// A list of strings in the given wire encoding.
pub fn string_list_with(
  name: String,
  description: String,
  encoding encoding: ListEncoding,
) -> VarBuilder(List(String)) {
  list_builder(
    name,
    description,
    encoding,
    "string",
    Ok,
    fn(dyn) {
      case decode.run(dyn, decode.string) {
        Ok(s) -> Ok(s)
        Error(_) -> Error(#(InvalidType, "is not a string"))
      }
    },
    json.String,
    json_decode,
  )
}

/// A list of 64-bit integers in the given wire encoding; see `int_list`.
pub fn int_list_with(
  name: String,
  description: String,
  encoding encoding: ListEncoding,
) -> VarBuilder(List(Int)) {
  let b =
    list_builder(
      name,
      description,
      encoding,
      "int",
      parse_int,
      fn(dyn) {
        case decode.run(dyn, decode.int) {
          Error(_) -> Error(#(InvalidType, "is not an integer"))
          Ok(n) ->
            case int_limits() {
              Ok(#(lo, hi)) if n < lo || n > hi ->
                Error(#(OutOfRange, outside_safe_range))
              // The same range checks as the other encodings.
              _ -> parse_int(int.to_string(n))
            }
        }
      },
      json.Int,
      json_decode,
    )
  case int_limits() {
    Error(Nil) -> b
    Ok(#(lo, hi)) ->
      b
      |> set_field("itemMin", json.Int(lo))
      |> set_field("itemMax", json.Int(hi))
      |> add_check(fn(l) {
        each_item(l, fn(v) { bound(v < lo || v > hi, outside_safe_range) })
      })
  }
}

// ---- contract-first: exact 64-bit integers ------------------------------------
//
// Contract-first mode holds every 64-bit integer exactly, on JavaScript too,
// where an `Int` is a double: there an integer beyond ±(2^53 − 1) is read
// as its decimal text (`exact_int.Big`). Bounds stay within the safe range
// on JavaScript (wider ones are declaration errors), so a `Big` value is
// compared by its sign. Not part of the public API.

/// An `int` variable whose value is any 64-bit integer, held exactly.
@internal
pub fn exact_int(name: String, description: String) -> VarBuilder(ExactInt) {
  builder(name, "int", description, parse_exact_int, exact_json)
  // A Small beyond the safe range can only be a default read from JSON on
  // JavaScript, already rounded.
  |> add_check(fn(v) { bound(!small_holds(v), outside_safe_range) })
}

/// A list of 64-bit integers, held exactly; a `json` list is parsed
/// keeping big integer literals exact.
@internal
pub fn exact_int_list_with(
  name: String,
  description: String,
  encoding encoding: ListEncoding,
) -> VarBuilder(List(ExactInt)) {
  list_builder(
    name,
    description,
    encoding,
    "int",
    parse_exact_int,
    fn(dyn) {
      case decode.run(dyn, decode.int), big_literal(dyn) {
        _, Ok(text) -> parse_exact_int(text)
        Ok(n), _ ->
          case int_limits() {
            // A number JSON.parse could not hold: not an integer literal.
            Ok(#(lo, hi)) if n < lo || n > hi ->
              Error(#(OutOfRange, "is outside the 64-bit integer range"))
            _ -> parse_exact_int(int.to_string(n))
          }
        Error(_), _ -> Error(#(InvalidType, "is not an integer"))
      }
    },
    exact_json,
    json_decode_exact,
  )
  |> add_check(fn(l) {
    each_item(l, fn(v) { bound(!small_holds(v), outside_safe_range) })
  })
}

/// `min` for an exact int.
@internal
pub fn exact_min(b: VarBuilder(ExactInt), n: Int) -> VarBuilder(ExactInt) {
  set_field(b, "min", json.Int(n))
  |> within_limits(n, "min")
  |> add_check(fn(v) {
    bound(exact_int.compare(v, n) == order.Lt, "below min " <> int.to_string(n))
  })
}

/// `max` for an exact int.
@internal
pub fn exact_max(b: VarBuilder(ExactInt), n: Int) -> VarBuilder(ExactInt) {
  set_field(b, "max", json.Int(n))
  |> within_limits(n, "max")
  |> add_check(fn(v) {
    bound(exact_int.compare(v, n) == order.Gt, "above max " <> int.to_string(n))
  })
}

/// `itemMin` for an exact int list.
@internal
pub fn exact_item_min(
  b: VarBuilder(List(ExactInt)),
  n: Int,
) -> VarBuilder(List(ExactInt)) {
  set_field(b, "itemMin", json.Int(n))
  |> within_limits(n, "itemMin")
  |> add_check(fn(l) {
    each_item(l, fn(v) {
      bound(
        exact_int.compare(v, n) == order.Lt,
        "below itemMin " <> int.to_string(n),
      )
    })
  })
}

/// `itemMax` for an exact int list.
@internal
pub fn exact_item_max(
  b: VarBuilder(List(ExactInt)),
  n: Int,
) -> VarBuilder(List(ExactInt)) {
  set_field(b, "itemMax", json.Int(n))
  |> within_limits(n, "itemMax")
  |> add_check(fn(l) {
    each_item(l, fn(v) {
      bound(
        exact_int.compare(v, n) == order.Gt,
        "above itemMax " <> int.to_string(n),
      )
    })
  })
}

/// Checks a `json` variable's value with `check` (contract-first mode's
/// JSON Schema validation); its messages are `schema_mismatch`.
@internal
pub fn check_json(
  b: VarBuilder(a),
  check: fn(a) -> List(String),
) -> VarBuilder(a) {
  add_check(b, fn(v) {
    case check(v) {
      [] -> Ok(Nil)
      problems -> Error(#(SchemaMismatch, string.join(problems, "; ")))
    }
  })
}

fn parse_exact_int(s: String) -> Result(ExactInt, Problem) {
  let #(negative, body) = case s {
    "-" <> r -> #(True, r)
    "+" <> r -> #(False, r)
    r -> #(False, r)
  }
  case all_digits(body) {
    False -> Error(#(InvalidType, "is not an integer"))
    True ->
      case fits_int64(s, body) {
        False -> Error(#(OutOfRange, "is outside the 64-bit integer range"))
        True -> {
          let digits = trim_zeros(body)
          case int_limits(), exact_int.beyond_safe(digits) {
            Ok(_), True ->
              Ok(
                Big(case negative {
                  True -> "-" <> digits
                  False -> digits
                }),
              )
            _, _ -> {
              let assert Ok(n) = int.parse(string.replace(s, "+", ""))
              Ok(Small(n))
            }
          }
        }
      }
  }
}

fn small_holds(v: ExactInt) -> Bool {
  case v, int_limits() {
    Small(n), Ok(#(lo, hi)) -> n >= lo && n <= hi
    _, _ -> True
  }
}

// A Big value is only ever read from the environment, never written to a
// contract; its JSON is the nearest double.
fn exact_json(v: ExactInt) -> Json {
  case v {
    Small(n) -> json.Int(n)
    Big(text) -> {
      let assert Ok(n) = int.parse(text)
      json.Int(n)
    }
  }
}

// JSON text decoded keeping integer literals beyond ±(2^53 − 1) exact on
// JavaScript, as values `big_literal` reads; the same as json_decode on
// Erlang.
@external(erlang, "docuconf_ffi", "json_decode")
@external(javascript, "./docuconf_ffi.mjs", "json_decode_exact")
fn json_decode_exact(text: String) -> Result(Dynamic, String)

@external(erlang, "docuconf_ffi", "big_literal")
@external(javascript, "./docuconf_ffi.mjs", "big_literal")
fn big_literal(value: Dynamic) -> Result(String, Nil)

fn list_builder(
  name: String,
  description: String,
  encoding: ListEncoding,
  items: String,
  parse_item: fn(String) -> Result(a, Problem),
  json_item: fn(Dynamic) -> Result(a, Problem),
  encode_item: fn(a) -> Json,
  decode_array: fn(String) -> Result(Dynamic, String),
) -> VarBuilder(List(a)) {
  let parse_all = fn(items: List(b), parse: fn(b) -> Result(a, Problem)) {
    items
    |> list.index_map(fn(item, i) { #(item, i) })
    |> list.try_map(fn(pair) {
      case parse(pair.0) {
        Ok(v) -> Ok(v)
        Error(#(code, msg)) ->
          Error(#(code, "item " <> int.to_string(pair.1 + 1) <> " " <> msg))
      }
    })
  }
  let parse = case encoding {
    Csv(separator) -> fn(s) {
      parse_all(string.split(s, separator), parse_item)
    }
    JsonArray -> fn(s) {
      case decode_array(s) {
        Error(_) -> Error(#(InvalidType, "is not a JSON array"))
        Ok(dyn) ->
          case decode.run(dyn, decode.list(decode.dynamic)) {
            Error(_) -> Error(#(InvalidType, "is not a JSON array"))
            Ok(items) -> parse_all(items, json_item)
          }
      }
    }
    Indexed -> fn(s) { parse_all([s], parse_item) }
  }
  // Indexed items, and the items of a list from a config-file overlay.
  let b =
    VarBuilder(
      ..builder(name, "list", description, parse, fn(l) {
        json.array(l, encode_item)
      }),
      parse_items: Some(fn(items) { parse_all(items, parse_item) }),
    )
    |> set_field("items", json.String(items))
  case encoding {
    Csv(separator) -> {
      let b =
        b
        |> set_field("encoding", json.String("csv"))
        |> set_field("separator", json.String(separator))
      case separator {
        "" -> add_problem(b, "separator must not be empty")
        _ -> b
      }
    }
    JsonArray -> set_field(b, "encoding", json.String("json"))
    Indexed -> set_field(b, "encoding", json.String("indexed"))
  }
}

/// A JSON value decoded into your own type with a `gleam/dynamic/decode`
/// decoder; `encode` writes a `default` into the contract. Attach the JSON
/// Schema of the type with `schema`, so the platform checks the same shape.
/// A value the decoder rejects is `schema_mismatch`.
pub fn json(
  name: String,
  description: String,
  decoder decoder: Decoder(a),
  encode encode: fn(a) -> Json,
) -> VarBuilder(a) {
  builder(
    name,
    "json",
    description,
    fn(s) {
      case json_decode(s) {
        Error(_) -> Error(#(InvalidType, "is not valid JSON"))
        Ok(dyn) ->
          case decode.run(dyn, decoder) {
            Ok(v) -> Ok(v)
            Error(errors) ->
              Error(#(
                SchemaMismatch,
                "does not decode: " <> decode_errors(errors),
              ))
          }
      }
    },
    encode,
  )
}

// ---- key sets -----------------------------------------------------------------

/// The keys of a `keySet` variable (SPEC §4.3, §6.1): secret keys that are
/// all valid at once, so one can be rotated without an outage. Read them
/// with `keys`, check a candidate with `contains`, or run your own check
/// (an HMAC comparison) against every key with `any_key`.
///
/// A key set is always secret: it prints as `KeySet(//fn() { ... })` with
/// `string.inspect` and `echo`, and no error message holds a key. Two key
/// sets never compare equal with `==`; compare what `keys` returns.
pub opaque type KeySet {
  // Held in a closure, as a Secret is: printers show a function.
  KeySet(fn() -> List(String))
}

/// The keys, in the order the platform gave them.
pub fn keys(set: KeySet) -> List(String) {
  let KeySet(keys) = set
  keys()
}

/// Whether `candidate` is one of the keys, in constant time: every key is
/// compared, each through a SHA-256 digest compared without stopping at the
/// first difference, so the time taken says nothing about the keys.
pub fn contains(set: KeySet, candidate: String) -> Bool {
  any_key(set, fn(key) { secure_equal(key, candidate) })
}

/// Runs `check` against every key and returns whether any passed, without
/// stopping at the first match, so the time taken does not reveal which
/// key matched. Use it to verify a signature with each key:
///
/// ```gleam
/// docuconf.any_key(config.webhook_keys, fn(key) {
///   docuconf.secure_equal(hmac_sha256(key, body), signature)
/// })
/// ```
pub fn any_key(set: KeySet, check: fn(String) -> Bool) -> Bool {
  keys(set)
  |> list.map(check)
  |> list.fold(False, fn(any, ok) { any || ok })
}

/// Compares two strings in constant time (through their SHA-256 digests),
/// for signatures and keys.
@external(erlang, "docuconf_ffi", "secure_equal")
@external(javascript, "./docuconf_ffi.mjs", "secure_equal")
pub fn secure_equal(a: String, b: String) -> Bool

/// A key set in the `csv` encoding with `,` between keys:
/// `WEBHOOK_KEYS=old,new` during a rotation. See `key_set_with`.
pub fn key_set(name: String, description: String) -> VarBuilder(KeySet) {
  key_set_with(name, description, encoding: Csv(","))
}

/// A key set (`type: keySet`, SPEC §4.3) in the given list encoding. It is
/// always secret, so it has no default and no examples. It holds 1 to 2
/// keys unless `min_keys` and `max_keys` say otherwise; fewer is
/// `too_few_items`, more `too_many_items`. A key outside `key_min_length`
/// and `key_max_length`, and an empty key whatever the bounds (a stray
/// separator), is `out_of_range`; the message names the key by its
/// position, counted from 1 as received (`old,` is `key 2 is empty`).
/// Keys are never trimmed.
///
/// Finish it with `required` or `optional`:
///
/// ```gleam
/// use webhook_keys <- docuconf.env(
///   docuconf.key_set("WEBHOOK_KEYS", "Keys that verify webhook signatures")
///   |> docuconf.key_min_length(32)
///   |> docuconf.key_max_length(256)
///   |> docuconf.required,
/// )
/// ```
pub fn key_set_with(
  name: String,
  description: String,
  encoding encoding: ListEncoding,
) -> VarBuilder(KeySet) {
  let l =
    list_builder(
      name,
      description,
      encoding,
      "string",
      Ok,
      fn(dyn) {
        case decode.run(dyn, decode.string) {
          Ok(s) -> Ok(s)
          Error(_) -> Error(#(InvalidType, "is not a string"))
        }
      },
      json.String,
      json_decode,
    )
  let wrap = fn(r: Result(List(String), Problem)) {
    result.map(r, fn(keys) { KeySet(fn() { keys }) })
  }
  VarBuilder(
    meta: VarMeta(
      ..l.meta,
      type_: "keySet",
      secret: True,
      fields: list.filter(l.meta.fields, fn(f) { f.0 != "items" }),
    ),
    parse: fn(s) {
      // A key in a json array is a JSON string, like a string list's item.
      l.parse(s)
      |> result.map_error(fn(e) {
        case e {
          #(code, "item " <> rest) -> #(code, "key " <> rest)
          _ -> e
        }
      })
      |> wrap
    },
    parse_items: option.map(l.parse_items, fn(parse) {
      fn(items) { wrap(parse(items)) }
    }),
    check: fn(_) { Ok(Nil) },
    encode: fn(set) { json.array(keys(set), json.String) },
  )
  |> key_limits(1, 2, None, None)
}

/// The fewest keys the set may hold (default 1, at least 1), exported as
/// `minKeys`. Fewer is `too_few_items`.
pub fn min_keys(b: VarBuilder(KeySet), n: Int) -> VarBuilder(KeySet) {
  let #(_, hi, kmin, kmax) = limits_of(b)
  key_limits(b, n, hi, kmin, kmax)
}

/// The most keys the set may hold (default 2, at least `min_keys`),
/// exported as `maxKeys`. More is `too_many_items`.
pub fn max_keys(b: VarBuilder(KeySet), n: Int) -> VarBuilder(KeySet) {
  let #(lo, _, kmin, kmax) = limits_of(b)
  key_limits(b, lo, n, kmin, kmax)
}

/// The shortest each key may be, in characters (Unicode code points),
/// exported as `keyMinLength`. A shorter key is `out_of_range`; its message
/// gives the key's position and length, never the key.
pub fn key_min_length(b: VarBuilder(KeySet), n: Int) -> VarBuilder(KeySet) {
  let #(lo, hi, _, kmax) = limits_of(b)
  key_limits(b, lo, hi, Some(n), kmax)
}

/// The longest each key may be, in characters, exported as `keyMaxLength`.
pub fn key_max_length(b: VarBuilder(KeySet), n: Int) -> VarBuilder(KeySet) {
  let #(lo, hi, kmin, _) = limits_of(b)
  key_limits(b, lo, hi, kmin, Some(n))
}

fn limits_of(b: VarBuilder(KeySet)) -> #(Int, Int, Option(Int), Option(Int)) {
  let get = fn(key) {
    case list.key_find(b.meta.fields, key) {
      Ok(json.Int(n)) -> Some(n)
      _ -> None
    }
  }
  #(
    option.unwrap(get("minKeys"), 1),
    option.unwrap(get("maxKeys"), 2),
    get("keyMinLength"),
    get("keyMaxLength"),
  )
}

// Sets every limit at once and rebuilds the check from them, so a later
// call replaces the default rather than adding to it.
fn key_limits(
  b: VarBuilder(KeySet),
  lo: Int,
  hi: Int,
  kmin: Option(Int),
  kmax: Option(Int),
) -> VarBuilder(KeySet) {
  let opt = fn(b, key, v) {
    case v {
      Some(n) -> set_field(b, key, json.Int(n))
      None -> b
    }
  }
  let b =
    b
    |> set_field("minKeys", json.Int(lo))
    |> set_field("maxKeys", json.Int(hi))
    |> opt("keyMinLength", kmin)
    |> opt("keyMaxLength", kmax)
  let problems =
    list.flatten([
      when(lo < 1, "min_keys must be at least 1"),
      when(hi < lo, "max_keys must be at least min_keys"),
      when(option.unwrap(kmin, 1) < 1, "key_min_length must be at least 1"),
      when(option.unwrap(kmax, 1) < 1, "key_max_length must be at least 1"),
      case kmin, kmax {
        Some(a), Some(z) if a > z -> [
          "key_min_length "
          <> int.to_string(a)
          <> " is greater than key_max_length "
          <> int.to_string(z),
        ]
        _, _ -> []
      },
    ])
  let meta =
    VarMeta(
      ..b.meta,
      problems: list.filter(b.meta.problems, fn(p) {
          !list.any(
            ["min_keys", "max_keys", "key_min_length", "key_max_length"],
            string.starts_with(p, _),
          )
        })
        |> list.append(problems),
    )
  VarBuilder(..b, meta:, check: fn(set) {
    let ks = keys(set)
    let n = list.length(ks)
    case n < lo, n > hi {
      True, _ ->
        Error(#(
          TooFewItems,
          "has "
            <> int.to_string(n)
            <> " keys, fewer than minKeys "
            <> int.to_string(lo),
        ))
      _, True ->
        Error(#(
          TooManyItems,
          "has "
            <> int.to_string(n)
            <> " keys, more than maxKeys "
            <> int.to_string(hi),
        ))
      _, _ ->
        ks
        |> list.index_map(fn(k, i) { #(char_count(k), i + 1) })
        |> list.try_each(fn(pair) {
          let #(len, i) = pair
          let what = "key " <> int.to_string(i) <> " is "
          case len, kmin, kmax {
            0, _, _ -> Error(#(OutOfRange, what <> "empty"))
            _, Some(m), _ if len < m ->
              Error(#(
                OutOfRange,
                what
                  <> int.to_string(len)
                  <> " characters, shorter than keyMinLength "
                  <> int.to_string(m),
              ))
            _, _, Some(m) if len > m ->
              Error(#(
                OutOfRange,
                what
                  <> int.to_string(len)
                  <> " characters, longer than keyMaxLength "
                  <> int.to_string(m),
              ))
            _, _, _ -> Ok(Nil)
          }
        })
    }
  })
}

/// The JSON Schema of a `json` variable, exported in the contract.
pub fn schema(b: VarBuilder(a), schema: Json) -> VarBuilder(a) {
  case b.meta.type_ {
    "json" -> set_field(b, "schema", schema)
    _ -> add_problem(b, "schema only applies to json variables")
  }
}

fn decode_errors(errors: List(decode.DecodeError)) -> String {
  errors
  |> list.map(fn(e) {
    "$"
    <> string.concat(list.map(e.path, fn(p) { "." <> p }))
    <> ": expected "
    <> e.expected
  })
  |> string.join("; ")
}

// ---- constraints ------------------------------------------------------------

fn set_field(b: VarBuilder(a), key: String, value: Json) -> VarBuilder(a) {
  let fields = case list.key_find(b.meta.fields, key) {
    Ok(_) -> list.key_set(b.meta.fields, key, value)
    Error(Nil) -> list.append(b.meta.fields, [#(key, value)])
  }
  VarBuilder(..b, meta: VarMeta(..b.meta, fields:))
}

fn add_problem(b: VarBuilder(a), problem: String) -> VarBuilder(a) {
  VarBuilder(
    ..b,
    meta: VarMeta(..b.meta, problems: list.append(b.meta.problems, [problem])),
  )
}

fn add_check(
  b: VarBuilder(a),
  check: fn(a) -> Result(Nil, Problem),
) -> VarBuilder(a) {
  let previous = b.check
  VarBuilder(..b, check: fn(v) {
    case previous(v) {
      Ok(Nil) -> check(v)
      e -> e
    }
  })
}

fn only(b: VarBuilder(a), types: List(String), what: String) -> VarBuilder(a) {
  case list.contains(types, b.meta.type_) {
    True -> b
    False ->
      add_problem(
        b,
        what <> " does not apply to a " <> b.meta.type_ <> " variable",
      )
  }
}

/// Minimum length in characters (string variables). Lengths count
/// Unicode code points, never bytes: `日本` is 2 characters.
pub fn min_length(b: VarBuilder(String), n: Int) -> VarBuilder(String) {
  only(b, ["string"], "min_length")
  |> not_negative(n, "min_length")
  |> set_field("minLength", json.Int(n))
  |> add_check(fn(s) {
    let len = char_count(s)
    case len < n {
      True ->
        Error(#(
          OutOfRange,
          "is "
            <> int.to_string(len)
            <> " characters, shorter than minLength "
            <> int.to_string(n),
        ))
      False -> Ok(Nil)
    }
  })
}

/// Maximum length in characters (Unicode code points), exported as
/// `maxLength`, for `string`, `url` and `json` variables. A longer value is
/// `out_of_range`; for a secret the message gives the length, never the
/// value.
///
/// A `json` value is measured as the app receives it, before it is parsed,
/// whitespace included; its `default` is measured as compact JSON, as the
/// platform renders it.
pub fn max_length(b: VarBuilder(a), n: Int) -> VarBuilder(a) {
  let b =
    only(b, ["string", "url", "json"], "max_length")
    |> not_negative(n, "max_length")
    |> set_field("maxLength", json.Int(n))
  case b.meta.type_ {
    "json" -> {
      let parse = b.parse
      VarBuilder(..b, parse: fn(s) {
        case parse(s) {
          Ok(v) ->
            case too_long(s, n, " characters of JSON") {
              Ok(Nil) -> Ok(v)
              Error(e) -> Error(e)
            }
          e -> e
        }
      })
    }
    _ -> {
      let encode = b.encode
      add_check(b, fn(v) {
        case encode(v) {
          json.String(s) -> too_long(s, n, " characters")
          _ -> Ok(Nil)
        }
      })
    }
  }
}

fn too_long(s: String, n: Int, unit: String) -> Result(Nil, Problem) {
  let len = char_count(s)
  case len > n {
    True ->
      Error(#(
        OutOfRange,
        "is "
          <> int.to_string(len)
          <> unit
          <> ", longer than maxLength "
          <> int.to_string(n),
      ))
    False -> Ok(Nil)
  }
}

// The length of a string in characters: Unicode code points, as SPEC §4.3
// counts them (not graphemes, bytes or UTF-16 units).
fn char_count(s: String) -> Int {
  list.length(string.to_utf_codepoints(s))
}

fn not_negative(b: VarBuilder(a), n: Int, what: String) -> VarBuilder(a) {
  case n < 0 {
    True -> add_problem(b, what <> " must not be negative")
    False -> b
  }
}

/// The shortest each item of a string list may be, in characters (Unicode
/// code points), exported as `itemMinLength`. A shorter item is
/// `out_of_range`. Items are measured after the list is split, so a `csv`
/// separator never counts.
pub fn item_min_length(
  b: VarBuilder(List(String)),
  n: Int,
) -> VarBuilder(List(String)) {
  only(b, ["list"], "item_min_length")
  |> not_negative(n, "item_min_length")
  |> set_field("itemMinLength", json.Int(n))
  |> item_lengths_in_order
  |> add_check(fn(l) {
    each_item(l, fn(s) {
      let len = char_count(s)
      bound(
        len < n,
        int.to_string(len)
          <> " characters, shorter than itemMinLength "
          <> int.to_string(n),
      )
    })
  })
}

/// The longest each item of a string list may be, in characters (Unicode
/// code points), exported as `itemMaxLength`. A longer item is
/// `out_of_range`.
pub fn item_max_length(
  b: VarBuilder(List(String)),
  n: Int,
) -> VarBuilder(List(String)) {
  only(b, ["list"], "item_max_length")
  |> not_negative(n, "item_max_length")
  |> set_field("itemMaxLength", json.Int(n))
  |> item_lengths_in_order
  |> add_check(fn(l) {
    each_item(l, fn(s) {
      let len = char_count(s)
      bound(
        len > n,
        int.to_string(len)
          <> " characters, longer than itemMaxLength "
          <> int.to_string(n),
      )
    })
  })
}

fn item_lengths_in_order(b: VarBuilder(a)) -> VarBuilder(a) {
  case
    list.key_find(b.meta.fields, "itemMinLength"),
    list.key_find(b.meta.fields, "itemMaxLength")
  {
    Ok(json.Int(lo)), Ok(json.Int(hi)) if lo > hi ->
      add_problem(
        b,
        "item_min_length "
          <> int.to_string(lo)
          <> " is greater than item_max_length "
          <> int.to_string(hi),
      )
    _, _ -> b
  }
}

/// An RE2 pattern the value must match somewhere; anchor it with `^`/`$`.
pub fn pattern(b: VarBuilder(String), pattern: String) -> VarBuilder(String) {
  let b =
    only(b, ["string"], "pattern")
    |> set_field("pattern", json.String(pattern))
  case re2.check(pattern) {
    Error(msg) ->
      add_problem(b, "pattern " <> json.quote(pattern) <> " " <> msg)
    Ok(Nil) ->
      add_check(b, fn(s) {
        case re2.matches(pattern, s) {
          True -> Ok(Nil)
          False ->
            Error(#(
              PatternMismatch,
              "does not match pattern " <> json.quote(pattern),
            ))
        }
      })
  }
}

/// The smallest value allowed, exported as `min`. A smaller value is
/// `out_of_range`.
pub fn min_int(b: VarBuilder(Int), n: Int) -> VarBuilder(Int) {
  set_field(b, "min", json.Int(n))
  |> within_limits(n, "min_int")
  |> add_check(fn(v) { bound(v < n, "below min " <> int.to_string(n)) })
}

/// The largest value allowed, exported as `max`. A larger value is
/// `out_of_range`.
pub fn max_int(b: VarBuilder(Int), n: Int) -> VarBuilder(Int) {
  set_field(b, "max", json.Int(n))
  |> within_limits(n, "max_int")
  |> add_check(fn(v) { bound(v > n, "above max " <> int.to_string(n)) })
}

/// The smallest item an int list may hold, exported as `itemMin`. An item
/// below it is `out_of_range`.
pub fn item_min(b: VarBuilder(List(Int)), n: Int) -> VarBuilder(List(Int)) {
  set_field(b, "itemMin", json.Int(n))
  |> within_limits(n, "item_min")
  |> add_check(fn(l) {
    each_item(l, fn(v) { bound(v < n, "below itemMin " <> int.to_string(n)) })
  })
}

/// The largest item an int list may hold, exported as `itemMax`. An item
/// above it is `out_of_range`.
pub fn item_max(b: VarBuilder(List(Int)), n: Int) -> VarBuilder(List(Int)) {
  set_field(b, "itemMax", json.Int(n))
  |> within_limits(n, "item_max")
  |> add_check(fn(l) {
    each_item(l, fn(v) { bound(v > n, "above itemMax " <> int.to_string(n)) })
  })
}

// Checks every item, naming the first that fails (counting from 1).
fn each_item(
  items: List(a),
  check: fn(a) -> Result(Nil, Problem),
) -> Result(Nil, Problem) {
  items
  |> list.index_map(fn(item, i) { #(item, i) })
  |> list.try_each(fn(pair) {
    case check(pair.0) {
      Ok(Nil) -> Ok(Nil)
      Error(#(code, msg)) ->
        Error(#(code, "item " <> int.to_string(pair.1 + 1) <> " " <> msg))
    }
  })
}

/// The smallest value allowed, exported as `min`.
pub fn min_float(b: VarBuilder(Float), n: Float) -> VarBuilder(Float) {
  set_field(b, "min", json.Float(n))
  |> add_check(fn(v) { bound(v <. n, "below min " <> float.to_string(n)) })
}

/// The largest value allowed, exported as `max`.
pub fn max_float(b: VarBuilder(Float), n: Float) -> VarBuilder(Float) {
  set_field(b, "max", json.Float(n))
  |> add_check(fn(v) { bound(v >. n, "above max " <> float.to_string(n)) })
}

/// The shortest duration allowed: `min_duration(duration.seconds(1))`.
pub fn min_duration(
  b: VarBuilder(Duration),
  min: Duration,
) -> VarBuilder(Duration) {
  set_field(b, "min", json.String(duration.to_string(min)))
  |> add_check(fn(v) {
    bound(
      duration.compare(v, min) == order.Lt,
      "below min " <> duration.to_string(min),
    )
  })
}

/// The longest duration allowed: `max_duration(duration.minutes(5))`.
pub fn max_duration(
  b: VarBuilder(Duration),
  max: Duration,
) -> VarBuilder(Duration) {
  set_field(b, "max", json.String(duration.to_string(max)))
  |> add_check(fn(v) {
    bound(
      duration.compare(v, max) == order.Gt,
      "above max " <> duration.to_string(max),
    )
  })
}

fn bound(bad: Bool, msg: String) -> Result(Nil, Problem) {
  case bad {
    True -> Error(#(OutOfRange, "is " <> msg))
    False -> Ok(Nil)
  }
}

/// The URL schemes allowed (url variables).
pub fn schemes(
  b: VarBuilder(String),
  schemes: List(String),
) -> VarBuilder(String) {
  let b = case schemes {
    [] -> add_problem(b, "schemes must not be empty")
    _ -> b
  }
  only(b, ["url"], "schemes")
  |> set_field("schemes", json.array(schemes, json.String))
  |> add_check(fn(s) {
    let scheme = case string.split_once(s, "://") {
      Ok(#(scheme, _)) -> scheme
      Error(Nil) -> ""
    }
    case list.contains(schemes, scheme) {
      True -> Ok(Nil)
      False ->
        Error(#(
          InvalidScheme,
          "scheme is not one of " <> string.join(schemes, ", "),
        ))
    }
  })
}

/// The fewest items a list may hold, exported as `minItems`. Fewer is
/// `too_few_items`.
pub fn min_items(b: VarBuilder(List(a)), n: Int) -> VarBuilder(List(a)) {
  set_field(b, "minItems", json.Int(n))
  |> add_check(fn(l) {
    let len = list.length(l)
    case len < n {
      True ->
        Error(#(
          TooFewItems,
          "has "
            <> int.to_string(len)
            <> " items, fewer than minItems "
            <> int.to_string(n),
        ))
      False -> Ok(Nil)
    }
  })
}

/// The most items a list may hold, exported as `maxItems`. More is
/// `too_many_items`.
pub fn max_items(b: VarBuilder(List(a)), n: Int) -> VarBuilder(List(a)) {
  set_field(b, "maxItems", json.Int(n))
  |> add_check(fn(l) {
    let len = list.length(l)
    case len > n {
      True ->
        Error(#(
          TooManyItems,
          "has "
            <> int.to_string(len)
            <> " items, more than maxItems "
            <> int.to_string(n),
        ))
      False -> Ok(Nil)
    }
  })
}

/// The value must come from a secret reference. It is never printed in an
/// error, and the app gets it as a `Secret`, which `string.inspect` and
/// `echo` print redacted; read it with `reveal`.
///
/// Call `secret` after the constraints, just before `required` or
/// `optional`: constraints apply to the plain value. A secret cannot have a
/// default.
pub fn secret(b: VarBuilder(a)) -> VarBuilder(Secret(a)) {
  VarBuilder(
    meta: VarMeta(..b.meta, secret: True),
    parse: fn(s) { result.map(b.parse(s), conceal) },
    parse_items: option.map(b.parse_items, fn(parse) {
      fn(items) { result.map(parse(items), conceal) }
    }),
    check: fn(s) { b.check(reveal(s)) },
    encode: fn(s) { b.encode(reveal(s)) },
  )
}

/// Longer documentation for the variable, in CommonMark: why it exists and
/// when to change it. The description stays a one-line summary; `docuconf
/// docs` renders both into CONFIG.md and CONFIG.agents.md. Details are for
/// docs only and never read at runtime. At most 4000 characters (Unicode
/// code points), and not blank.
///
/// Gleam has no way to read a doc comment at run time, so details are
/// given here rather than taken from `///` comments.
pub fn details(b: VarBuilder(a), text: String) -> VarBuilder(a) {
  VarBuilder(..b, meta: VarMeta(..b.meta, details: Some(text)))
}

/// A group name for docs: related variables are listed together.
pub fn group(b: VarBuilder(a), group: String) -> VarBuilder(a) {
  VarBuilder(..b, meta: VarMeta(..b.meta, group: Some(group)))
}

/// Example values for docs. A secret cannot have examples.
pub fn examples(b: VarBuilder(a), examples: List(String)) -> VarBuilder(a) {
  VarBuilder(..b, meta: VarMeta(..b.meta, examples:))
}

/// The app's own name for the setting, where it differs, for docs.
pub fn config_key(b: VarBuilder(a), key: String) -> VarBuilder(a) {
  VarBuilder(..b, meta: VarMeta(..b.meta, config_key: Some(key)))
}

/// Marks the variable deprecated (SPEC §4.2): the platform should stop
/// setting it. `message` says what to use instead, or why the variable is
/// going away; it must not be blank and is at most 500 characters. A
/// deprecated variable that is set still loads and is still checked, and a
/// boot warning names it and the message, never the value. A required
/// variable cannot be deprecated: finish it with `optional` or `default`.
pub fn deprecated(b: VarBuilder(a), message: String) -> VarBuilder(a) {
  VarBuilder(..b, meta: VarMeta(..b.meta, deprecated: Some(message)))
}

/// The variable that replaces a deprecated one, exported as
/// `deprecated.replacedBy`: `deprecated("Use PORT instead") |> replaced_by("PORT")`.
pub fn replaced_by(b: VarBuilder(a), name: String) -> VarBuilder(a) {
  VarBuilder(..b, meta: VarMeta(..b.meta, replaced_by: Some(name)))
}

/// Silences the feature-flag naming warning (SPEC §10) for a deliberate
/// deploy-time switch.
pub fn deploy_time_switch(b: VarBuilder(a)) -> VarBuilder(a) {
  VarBuilder(..b, meta: VarMeta(..b.meta, flag_warning: False))
}

// ---- finishing variables ----------------------------------------------------

fn parse_and_check(b: VarBuilder(a), raw: Raw) -> Result(a, Problem) {
  let parsed = case raw, b.parse_items {
    Text(s), _ -> b.parse(s)
    Items(items), Some(parse_items) -> parse_items(items)
    Items(_), None -> Error(#(InvalidType, "is not an indexed list"))
  }
  case parsed {
    Ok(v) ->
      case b.check(v) {
        Ok(Nil) -> Ok(v)
        Error(e) -> Error(e)
      }
    Error(e) -> Error(e)
  }
}

/// The platform must set the variable.
pub fn required(b: VarBuilder(a)) -> Var(a) {
  Var(meta: VarMeta(..b.meta, required: True), read: fn(raw) {
    case raw {
      None -> Error(#(MissingRequired, "required, but not set"))
      Some(s) -> parse_and_check(b, s)
    }
  })
}

/// `required`, for a variable a `requiredIf` condition makes required at
/// this boot (SPEC §4.2.1), as contract-first mode reads it: the message
/// names the condition, `is required when TLS_ENABLED is true`.
@internal
pub fn required_when(b: VarBuilder(a), condition: String) -> Var(a) {
  Var(meta: VarMeta(..b.meta, required: True), read: fn(raw) {
    case raw {
      None -> Error(#(MissingRequired, "is required when " <> condition))
      Some(s) -> parse_and_check(b, s)
    }
  })
}

/// The variable may be unset; it is then `None`.
pub fn optional(b: VarBuilder(a)) -> Var(Option(a)) {
  Var(meta: b.meta, read: fn(raw) {
    case raw {
      None -> Ok(None)
      Some(s) ->
        case parse_and_check(b, s) {
          Ok(v) -> Ok(Some(v))
          Error(e) -> Error(e)
        }
    }
  })
}

/// The value used when the variable is unset. It must satisfy the
/// variable's own constraints (for an enum, be one of its values), or the
/// declaration is invalid.
pub fn default(b: VarBuilder(a), value: a) -> Var(a) {
  let problems = case b.meta.secret, b.check(value) {
    True, _ -> ["a secret must not have a default"]
    False, Ok(Nil) -> []
    False, Error(#(code, msg)) -> [
      "default does not satisfy the variable's constraints ("
      <> code_to_string(code)
      <> ": "
      <> msg
      <> ")",
    ]
  }
  // A json default is measured as the compact JSON the platform renders.
  let problems = case b.meta.type_, list.key_find(b.meta.fields, "maxLength") {
    "json", Ok(json.Int(n)) ->
      case too_long(json.to_string(b.encode(value)), n, " characters of JSON") {
        Ok(Nil) -> problems
        Error(#(code, msg)) ->
          list.append(problems, [
            "default does not satisfy the variable's constraints ("
            <> code_to_string(code)
            <> ": "
            <> msg
            <> ")",
          ])
      }
    _, _ -> problems
  }
  Var(
    meta: VarMeta(
      ..b.meta,
      default: Some(b.encode(value)),
      problems: list.append(b.meta.problems, problems),
    ),
    read: fn(raw) {
      case raw {
        None -> Ok(value)
        Some(s) -> parse_and_check(b, s)
      }
    },
  )
}

// ---- parsing ----------------------------------------------------------------

const digits = "0123456789"

fn all_digits(s: String) -> Bool {
  s != "" && list.all(string.to_graphemes(s), string.contains(digits, _))
}

fn parse_int(s: String) -> Result(Int, Problem) {
  let body = case s {
    "-" <> r | "+" <> r -> r
    r -> r
  }
  case all_digits(body) {
    False -> Error(#(InvalidType, "is not an integer"))
    True ->
      case fits_int64(s, body) {
        // SPEC §5: a well-formed integer beyond 64 bits is out of range.
        False -> Error(#(OutOfRange, "is outside the 64-bit integer range"))
        True -> {
          let assert Ok(n) = int.parse(string.replace(s, "+", ""))
          case int_limits() {
            // Beyond 2^53 the parsed number is rounded, but still outside.
            Ok(#(lo, hi)) if n < lo || n > hi ->
              Error(#(OutOfRange, outside_safe_range))
            _ -> Ok(n)
          }
        }
      }
  }
}

// Compares digit strings, so the check is exact on JavaScript too (where
// integers beyond 2^53 lose precision).
fn fits_int64(s: String, digits: String) -> Bool {
  let digits = case trim_zeros(digits) {
    "" -> "0"
    d -> d
  }
  let limit = case s {
    "-" <> _ -> "9223372036854775808"
    _ -> "9223372036854775807"
  }
  case int.compare(string.length(digits), 19) {
    order.Lt -> True
    order.Gt -> False
    order.Eq -> string.compare(digits, limit) != order.Gt
  }
}

fn trim_zeros(s: String) -> String {
  case s {
    "0" <> rest -> trim_zeros(rest)
    _ -> s
  }
}

fn parse_float(s: String) -> Result(Float, Problem) {
  let bad = Error(#(InvalidType, "is not a finite decimal number"))
  let #(sign, body) = case s {
    "-" <> r -> #("-", r)
    "+" <> r -> #("", r)
    r -> #("", r)
  }
  let #(mantissa, exponent) = case
    string.split_once(string.lowercase(body), "e")
  {
    Ok(#(m, e)) -> #(m, Some(e))
    Error(Nil) -> #(body, None)
  }
  let #(whole, frac) = case string.split_once(mantissa, ".") {
    Ok(#(w, f)) -> #(w, f)
    Error(Nil) -> #(mantissa, "")
  }
  let exp_ok = case exponent {
    None -> True
    Some("-" <> e) | Some("+" <> e) | Some(e) -> all_digits(e)
  }
  // SPEC §5: digits on both sides of the point, so `.5` and `5.` fail.
  let has_point = string.contains(mantissa, ".")
  let digits_ok = all_digits(whole) && { !has_point || all_digits(frac) }
  case digits_ok && exp_ok {
    False -> bad
    True -> {
      let normal =
        sign
        <> zero_if_empty(whole)
        <> "."
        <> zero_if_empty(frac)
        <> case exponent {
          Some(e) -> "e" <> e
          None -> ""
        }
      case parse_float_ffi(normal) {
        Ok(f) -> Ok(f)
        Error(Nil) -> bad
      }
    }
  }
}

fn zero_if_empty(s: String) -> String {
  case s {
    "" -> "0"
    _ -> s
  }
}

fn parse_float_ffi(s: String) -> Result(Float, Nil) {
  // float.parse handles "1.0e5". A value too large for a double fails on
  // Erlang and is infinite on JavaScript: neither is finite.
  case float.parse(s) {
    Ok(f) ->
      case f <=. max_double && f >=. 0.0 -. max_double {
        True -> Ok(f)
        False -> Error(Nil)
      }
    Error(Nil) -> Error(Nil)
  }
}

const max_double = 1.7976931348623157e308

fn is_url(s: String) -> Bool {
  case string.split_once(s, "://") {
    Ok(#(scheme, rest)) ->
      case string.to_graphemes(scheme) {
        [first, ..others] ->
          string.contains(letters, first)
          && list.all(others, string.contains(letters <> digits <> "+.-", _))
          && rest != ""
          && !list.any(string.to_graphemes(rest), is_space)
        [] -> False
      }
    Error(Nil) -> False
  }
}

fn is_space(c: String) -> Bool {
  c == " "
  || c == "\t"
  || c == "\n"
  || c == "\r"
  || c == "\u{000C}"
  || c == "\u{000B}"
}

const letters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"

// ---- files ------------------------------------------------------------------

/// A TLS key pair directory in the kubernetes.io/tls layout.
pub type Tls {
  Tls(dir: String, cert_file: String, key_file: String, ca_file: Option(String))
}

/// A PEM CA bundle.
pub type CaBundle {
  CaBundle(path: String, certificates: Int)
}

/// A key algorithm a TLS key pair may use, for `key_algorithms`.
pub type KeyAlgorithm {
  Rsa
  Ecdsa
  Ed25519
}

/// The format of a `keystore` file. `Jks` also reads JCEKS.
pub type KeystoreFormat {
  Pkcs12
  Jks
}

type FileOpts {
  FileOpts(
    pattern: Option(String),
    min_length: Option(Int),
    max_length: Option(Int),
    dns_names: List(String),
    key_algorithms: List(String),
    min_remaining: Option(Duration),
    require_ca: Bool,
    min_certificates: Int,
    password_var: Option(String),
    keystore_format: String,
  )
}

type Loaded(a) {
  Missing
  Failed(List(Problem))
  Loaded(a)
}

/// A file input being declared. Finish it with `file_required` or
/// `file_optional`.
pub opaque type FileBuilder(a) {
  FileBuilder(
    meta: FileMeta,
    opts: FileOpts,
    load: fn(String, FileOpts, Context) -> Loaded(a),
  )
}

/// A declared file input, ready for `file`.
pub opaque type File(a) {
  File(meta: FileMeta, load: fn(String, Context) -> Result(a, List(Problem)))
}

fn file_builder(
  name: String,
  type_: String,
  description: String,
  path: String,
  load: fn(String, FileOpts, Context) -> Loaded(a),
) -> FileBuilder(a) {
  FileBuilder(
    meta: FileMeta(
      name:,
      type_:,
      format: None,
      description:,
      details: None,
      required: False,
      secret: type_ == "tls" || type_ == "keystore",
      group: None,
      path:,
      path_env: None,
      reload: None,
      max_size: None,
      deprecated: None,
      replaced_by: None,
      fields: [],
      problems: [],
    ),
    opts: FileOpts(
      pattern: None,
      min_length: None,
      max_length: None,
      dns_names: [],
      key_algorithms: [],
      min_remaining: None,
      require_ca: False,
      min_certificates: 1,
      password_var: None,
      keystore_format: "pkcs12",
    ),
    load:,
  )
}

/// A JSON config file decoded into your own type with a
/// `gleam/dynamic/decode` decoder. Attach the type's JSON Schema with
/// `file_schema`.
pub fn config_file(
  name: String,
  description: String,
  path path: String,
  decoder decoder: Decoder(a),
) -> FileBuilder(a) {
  config_file_with(
    name,
    description,
    path:,
    format: "json",
    parse: json_decode,
    decoder:,
  )
}

/// A YAML or TOML config file, read with a parser you supply (Gleam has none
/// built in), which turns the text into `Dynamic` for `decoder`. `format` is
/// `"json"`, `"yaml"` or `"toml"`.
pub fn config_file_with(
  name: String,
  description: String,
  path path: String,
  format format: String,
  parse parse: fn(String) -> Result(Dynamic, String),
  decoder decoder: Decoder(a),
) -> FileBuilder(a) {
  let b =
    file_builder(name, "config", description, path, fn(path, _opts, _ctx) {
      use text <- read_text(path)
      case parse(strip_bom(text)) {
        Error(why) ->
          Failed([
            #(
              FileMalformed,
              path
                <> " is not valid "
                <> string.uppercase(format)
                <> " ("
                <> why
                <> ")",
            ),
          ])
        Ok(dyn) ->
          case decode.run(dyn, decoder) {
            Ok(v) -> Loaded(v)
            Error(errors) ->
              Failed([
                #(
                  SchemaMismatch,
                  path <> " does not decode: " <> decode_errors(errors),
                ),
              ])
          }
      }
    })
  let b = FileBuilder(..b, meta: FileMeta(..b.meta, format: Some(format)))
  case list.contains(["json", "yaml", "toml"], format) {
    True -> b
    False -> file_problem(b, "format must be json, yaml or toml")
  }
}

/// Parses YAML for `config_file_with(format: "yaml", parse: docuconf.parse_yaml, ...)`.
/// It reads the YAML config files hold: block and flow mappings and lists,
/// plain, quoted and block scalars, and comments, resolving plain scalars
/// with the YAML 1.2 core schema (`yes` is a string, `0o17` an integer).
/// Anchors, aliases, tags and several documents in one file are reported
/// as errors, so the file is `file_malformed` rather than misread.
pub fn parse_yaml(text: String) -> Result(Dynamic, String) {
  yaml.parse(text) |> result.map(json_to_dynamic)
}

/// Parses TOML 1.0 for `config_file_with(format: "toml", parse: docuconf.parse_toml, ...)`.
/// Dates and times are read as their text.
pub fn parse_toml(text: String) -> Result(Dynamic, String) {
  toml.parse(text) |> result.map(json_to_dynamic)
}

fn json_to_dynamic(j: Json) -> Dynamic {
  case j {
    json.Null -> dynamic.nil()
    json.Bool(b) -> dynamic.bool(b)
    json.Int(i) -> dynamic.int(i)
    json.Float(f) -> dynamic.float(f)
    json.String(s) -> dynamic.string(s)
    json.Array(items) -> dynamic.list(list.map(items, json_to_dynamic))
    json.Object(fields) ->
      dynamic.properties(
        list.map(fields, fn(f) { #(dynamic.string(f.0), json_to_dynamic(f.1)) }),
      )
  }
}

/// A config file in any format, read as JSON and checked with `check`
/// (contract-first mode's JSON Schema validation), whose messages are
/// `schema_mismatch`.
@internal
pub fn config_file_json(
  name: String,
  description: String,
  path path: String,
  format format: String,
  check check: fn(Json) -> List(String),
) -> FileBuilder(Json) {
  let parse = case format {
    "yaml" -> yaml.parse
    "toml" -> toml.parse
    _ -> json.parse
  }
  let b =
    file_builder(name, "config", description, path, fn(path, _opts, _ctx) {
      use text <- read_text(path)
      case parse(strip_bom(text)) {
        Error(why) ->
          Failed([
            #(
              FileMalformed,
              path
                <> " is not valid "
                <> string.uppercase(format)
                <> " ("
                <> why
                <> ")",
            ),
          ])
        Ok(value) ->
          case check(value) {
            [] -> Loaded(value)
            problems ->
              Failed([
                #(
                  SchemaMismatch,
                  path
                    <> " does not match its schema: "
                    <> string.join(problems, "; "),
                ),
              ])
          }
      }
    })
  let b = FileBuilder(..b, meta: FileMeta(..b.meta, format: Some(format)))
  case list.contains(["json", "yaml", "toml"], format) {
    True -> b
    False -> file_problem(b, "format must be json, yaml or toml")
  }
}

/// The JSON Schema of a config file's type, exported in the contract.
pub fn file_schema(b: FileBuilder(a), schema: Json) -> FileBuilder(a) {
  file_field(b, "schema", schema)
}

/// A TLS key pair directory: `tls.crt`, `tls.key`, and `ca.crt` with
/// `require_ca`.
pub fn tls(
  name: String,
  description: String,
  path dir: String,
) -> FileBuilder(Tls) {
  file_builder(name, "tls", description, dir, load_tls)
}

/// Names the certificate must cover (a wildcard covers one label).
pub fn dns_names(b: FileBuilder(Tls), names: List(String)) -> FileBuilder(Tls) {
  FileBuilder(..b, opts: FileOpts(..b.opts, dns_names: names))
  |> file_field("dnsNames", json.array(names, json.String))
}

/// The key algorithms allowed for the key pair.
pub fn key_algorithms(
  b: FileBuilder(Tls),
  algorithms: List(KeyAlgorithm),
) -> FileBuilder(Tls) {
  let names =
    list.map(algorithms, fn(a) {
      case a {
        Rsa -> "RSA"
        Ecdsa -> "ECDSA"
        Ed25519 -> "Ed25519"
      }
    })
  FileBuilder(..b, opts: FileOpts(..b.opts, key_algorithms: names))
  |> file_field("keyAlgorithms", json.array(names, json.String))
}

/// The least validity the certificate must have left:
/// `min_remaining(duration.hours(720))`. Less is `certificate_expiring`.
pub fn min_remaining(b: FileBuilder(Tls), min: Duration) -> FileBuilder(Tls) {
  FileBuilder(..b, opts: FileOpts(..b.opts, min_remaining: Some(min)))
  |> file_field("minRemaining", json.String(duration.to_string(min)))
}

/// The directory must hold `ca.crt`, and `tls.crt` must chain to it.
pub fn require_ca(b: FileBuilder(Tls)) -> FileBuilder(Tls) {
  FileBuilder(..b, opts: FileOpts(..b.opts, require_ca: True))
  |> file_field("requireCA", json.Bool(True))
}

/// One or more PEM CA certificates.
pub fn ca_bundle(
  name: String,
  description: String,
  path path: String,
) -> FileBuilder(CaBundle) {
  file_builder(name, "caBundle", description, path, fn(path, opts, _ctx) {
    use text <- read_text(path)
    let #(total, good) = pem_count(text)
    case total, good {
      0, _ -> Failed([#(FileMalformed, path <> " holds no PEM certificate")])
      t, g if g < t ->
        Failed([
          #(
            FileMalformed,
            path
              <> ": "
              <> int.to_string(t - g)
              <> " certificate(s) cannot be parsed",
          ),
        ])
      _, g if g < opts.min_certificates ->
        Failed([
          #(
            FileMalformed,
            path
              <> " holds "
              <> int.to_string(g)
              <> " certificate(s), needs at least "
              <> int.to_string(opts.min_certificates),
          ),
        ])
      _, g -> Loaded(CaBundle(path, g))
    }
  })
}

/// The fewest certificates the bundle must hold (default 1).
pub fn min_certificates(
  b: FileBuilder(CaBundle),
  n: Int,
) -> FileBuilder(CaBundle) {
  FileBuilder(..b, opts: FileOpts(..b.opts, min_certificates: n))
  |> file_field("minCertificates", json.Int(n))
}

/// A PKCS#12 or JKS (or JCEKS) keystore. `password_var` names a declared
/// secret variable; when it is `None` or unset, the password is empty.
///
/// At boot the keystore is opened with that password on both targets:
/// neither OTP nor Node.js reads PKCS#12 or JKS, so docuconf parses the
/// file and verifies its integrity MAC (PKCS#12 with SHA-1 or SHA-2 MACs,
/// RFC 7292) or integrity digest (JKS, JCEKS). A match proves the password
/// is right and the file is intact; the keys are not decrypted. PBMAC1
/// MACs and BER indefinite-length PKCS#12 files are reported as
/// `keystore_unreadable`.
pub fn keystore(
  name: String,
  description: String,
  path path: String,
  format format: KeystoreFormat,
  password_var password_var: Option(String),
) -> FileBuilder(String) {
  let fmt = case format {
    Pkcs12 -> "pkcs12"
    Jks -> "jks"
  }
  let b =
    file_builder(
      name,
      "keystore",
      description,
      path,
      fn(path, opts, ctx: Context) {
        case read_file(path) {
          Error(why) -> Failed([unreadable(path, why)])
          Ok(bits) -> {
            let password = case opts.password_var {
              Some(var) -> dict.get(ctx.env, var) |> result.unwrap("")
              None -> ""
            }
            case keystore_verify(opts.keystore_format, bits, password) {
              Ok(Nil) -> Loaded(path)
              Error(why) -> {
                let via = case opts.password_var {
                  Some(var) -> " with the password from " <> var
                  None -> ""
                }
                Failed([
                  #(
                    KeystoreUnreadable,
                    path
                      <> ": cannot open the "
                      <> opts.keystore_format
                      <> " keystore"
                      <> via
                      <> " ("
                      <> why
                      <> ")",
                  ),
                ])
              }
            }
          }
        }
      },
    )
  let b =
    FileBuilder(
      ..b,
      meta: FileMeta(..b.meta, format: Some(fmt)),
      opts: FileOpts(..b.opts, password_var:, keystore_format: fmt),
    )
  case password_var {
    Some(v) -> file_field(b, "passwordVar", json.String(v))
    None -> b
  }
}

/// A text file, such as a licence key. The value is its content.
pub fn text(
  name: String,
  description: String,
  path path: String,
) -> FileBuilder(String) {
  file_builder(name, "text", description, path, fn(path, opts, _ctx) {
    use content <- read_text(path)
    let len = char_count(content)
    let problems =
      list.flatten([
        case opts.min_length {
          Some(n) if len < n -> [
            #(
              OutOfRange,
              path <> ": content is shorter than minLength " <> int.to_string(n),
            ),
          ]
          _ -> []
        },
        case opts.max_length {
          Some(n) if len > n -> [
            #(
              OutOfRange,
              path <> ": content is longer than maxLength " <> int.to_string(n),
            ),
          ]
          _ -> []
        },
        case opts.pattern {
          Some(p) ->
            case re2.matches(p, content) {
              True -> []
              False -> [
                #(
                  PatternMismatch,
                  path <> ": content does not match pattern " <> json.quote(p),
                ),
              ]
            }
          None -> []
        },
      ])
    case problems {
      [] -> Loaded(content)
      _ -> Failed(problems)
    }
  })
}

/// An RE2 pattern a text file's content must match.
pub fn text_pattern(
  b: FileBuilder(String),
  pattern: String,
) -> FileBuilder(String) {
  let b =
    FileBuilder(..b, opts: FileOpts(..b.opts, pattern: Some(pattern)))
    |> file_field("pattern", json.String(pattern))
    |> file_only(["text"], "text_pattern")
  case re2.check(pattern) {
    Ok(Nil) -> b
    Error(msg) ->
      file_problem(b, "pattern " <> json.quote(pattern) <> " " <> msg)
  }
}

/// The shortest content allowed, in characters.
pub fn text_min_length(b: FileBuilder(String), n: Int) -> FileBuilder(String) {
  FileBuilder(..b, opts: FileOpts(..b.opts, min_length: Some(n)))
  |> file_field("minLength", json.Int(n))
  |> file_only(["text"], "text_min_length")
}

/// The longest content allowed, in characters.
pub fn text_max_length(b: FileBuilder(String), n: Int) -> FileBuilder(String) {
  FileBuilder(..b, opts: FileOpts(..b.opts, max_length: Some(n)))
  |> file_field("maxLength", json.Int(n))
  |> file_only(["text"], "text_max_length")
}

/// Opaque bytes; only existence, readability and size are checked. The
/// value is the path.
pub fn binary(
  name: String,
  description: String,
  path path: String,
) -> FileBuilder(String) {
  file_builder(name, "binary", description, path, fn(path, _opts, _ctx) {
    case read_file(path) {
      Ok(_) -> Loaded(path)
      Error(why) -> Failed([unreadable(path, why)])
    }
  })
}

/// An environment variable the platform sets to the path.
pub fn path_env(b: FileBuilder(a), name: String) -> FileBuilder(a) {
  FileBuilder(..b, meta: FileMeta(..b.meta, path_env: Some(name)))
}

/// Upper bound in bytes.
pub fn max_size(b: FileBuilder(a), bytes: Int) -> FileBuilder(a) {
  FileBuilder(..b, meta: FileMeta(..b.meta, max_size: Some(bytes)))
}

/// Longer documentation for the file input, in CommonMark, as `details`
/// is for a variable.
pub fn file_details(b: FileBuilder(a), text: String) -> FileBuilder(a) {
  FileBuilder(..b, meta: FileMeta(..b.meta, details: Some(text)))
}

/// Marks the file input deprecated, as `deprecated` does a variable; a boot
/// warning names it when the file is present. A required file input cannot
/// be deprecated.
pub fn file_deprecated(b: FileBuilder(a), message: String) -> FileBuilder(a) {
  FileBuilder(..b, meta: FileMeta(..b.meta, deprecated: Some(message)))
}

/// The file input that replaces a deprecated one.
pub fn file_replaced_by(b: FileBuilder(a), name: String) -> FileBuilder(a) {
  FileBuilder(..b, meta: FileMeta(..b.meta, replaced_by: Some(name)))
}

/// A group name for docs: related inputs are listed together.
pub fn file_group(b: FileBuilder(a), group: String) -> FileBuilder(a) {
  FileBuilder(..b, meta: FileMeta(..b.meta, group: Some(group)))
}

/// The content must come from a secret store. The app gets the value as a
/// `Secret`, which prints redacted; read it with `reveal`. Call it last,
/// just before `file_required` or `file_optional`.
///
/// TLS and keystore inputs are always secret and need no `secret_file`:
/// their values are paths, not the key material.
pub fn secret_file(b: FileBuilder(a)) -> FileBuilder(Secret(a)) {
  FileBuilder(
    meta: FileMeta(..b.meta, secret: True),
    opts: b.opts,
    load: fn(path, opts, ctx) {
      case b.load(path, opts, ctx) {
        Loaded(v) -> Loaded(conceal(v))
        Failed(ps) -> Failed(ps)
        Missing -> Missing
      }
    },
  )
}

fn file_field(b: FileBuilder(a), key: String, value: Json) -> FileBuilder(a) {
  let fields = case list.key_find(b.meta.fields, key) {
    Ok(_) -> list.key_set(b.meta.fields, key, value)
    Error(Nil) -> list.append(b.meta.fields, [#(key, value)])
  }
  FileBuilder(..b, meta: FileMeta(..b.meta, fields:))
}

fn file_problem(b: FileBuilder(a), problem: String) -> FileBuilder(a) {
  FileBuilder(
    ..b,
    meta: FileMeta(..b.meta, problems: list.append(b.meta.problems, [problem])),
  )
}

fn file_only(
  b: FileBuilder(a),
  types: List(String),
  what: String,
) -> FileBuilder(a) {
  case list.contains(types, b.meta.type_) {
    True -> b
    False ->
      file_problem(
        b,
        what <> " does not apply to a " <> b.meta.type_ <> " file",
      )
  }
}

/// Transforms a declared file input's value, as `map` does a variable's.
pub fn map_file(input: File(a), with f: fn(a) -> b) -> File(b) {
  File(meta: input.meta, load: fn(path, ctx) {
    result.map(input.load(path, ctx), f)
  })
}

// ---- reload: watch ----------------------------------------------------------------

/// The value of a file input declared with `reload_watch`. Read the file's
/// current content with `current`, run code when it changes with
/// `on_change`, and report on its reloads with `reload_status`.
pub opaque type Watched(a) {
  Watched(cell: Cell(WatchState(a)))
}

type WatchState(a) {
  WatchState(
    value: a,
    paths: List(String),
    stamps: List(String),
    next_check: Int,
    reload: fn() -> Result(#(a, List(String)), List(Problem)),
    name: String,
    generation: Int,
    last_reload: Option(Int),
    last_rejected: Option(RejectedReload),
    hooks: List(#(Int, fn(a) -> Nil)),
    next_hook: Int,
    // True only on the state returned by the update that accepted a change,
    // so the caller that made that update, and no other, runs the hooks.
    accepted: Bool,
  )
}

/// Where a watched input stands, for a health check or a metric. See
/// `reload_status`.
pub type ReloadStatus {
  ReloadStatus(
    /// 1 after boot, plus one per accepted reload.
    generation: Int,
    /// When the last reload was accepted, in Unix milliseconds; `None`
    /// before the first one.
    last_reload: Option(Int),
    /// The last rejected change, cleared when a later change is accepted.
    last_rejected: Option(RejectedReload),
  )
}

/// A changed file that failed its checks and was not used. It names the
/// input and the violation codes, never the content.
pub type RejectedReload {
  RejectedReload(
    /// When the change was rejected, in Unix milliseconds.
    time: Int,
    /// The file input's name.
    input: String,
    codes: List(Code),
  )
}

/// How often, at most, the files of a watched input are looked at.
const watch_interval_ms = 1000

/// The app rereads the file when it changes, exported as `reload: watch`
/// (SPEC §4.6.2): a renewed certificate or an edited ConfigMap reaches the
/// app without a rollout. The value becomes a `Watched(a)`; `current`
/// returns the content as of now:
///
/// ```gleam
/// use routes <- docuconf.file(
///   docuconf.config_file("routes", "Routing table", path: "/etc/gw/routes/routes.json", decoder: routes_decoder())
///   |> docuconf.reload_watch
///   |> docuconf.file_required,
/// )
/// // later, per request:
/// let table = docuconf.current(config.routes)
/// ```
///
/// The files' size, modification time and inode (for a `tls` input, those
/// of `tls.crt`, `tls.key` and `ca.crt`) are looked at at most once a
/// second, following symlinks, so the symlink swap Kubernetes uses to
/// update a mounted volume counts as a change. They are looked at when the
/// app calls `current` or `reload_status`, and, while an `on_change` hook
/// is registered, by a background check once a second. A changed file is
/// checked exactly as at boot, with the boot environment (so a keystore is
/// opened with the password read at boot). When it fails (or is gone), the
/// previous content stays current and a warning naming the input and the
/// problem is printed to stderr.
///
/// Call it before `secret_file`, `file_required` or `file_optional`.
pub fn reload_watch(b: FileBuilder(a)) -> FileBuilder(Watched(a)) {
  FileBuilder(
    meta: FileMeta(..b.meta, reload: Some("watch")),
    opts: b.opts,
    load: fn(path, opts, ctx) {
      let paths = watch_paths(b.meta.type_, path)
      let stamps = fn() { list.map(paths, stamp) }
      let before = stamps()
      case b.load(path, opts, ctx) {
        Missing -> Missing
        Failed(ps) -> Failed(ps)
        Loaded(v) -> {
          let reload = fn() {
            let now = stamps()
            // The environment is the one read at boot, as a process's does
            // not change; the clock is read again unless `at_time` fixed it.
            let ctx =
              Context(..ctx, now: option.lazy_unwrap(ctx.clock, now_unix))
            case check_file(b, path, ctx) {
              Loaded(v) -> Ok(#(v, now))
              Failed(ps) -> Error(ps)
              Missing -> Error([#(FileMissing, path <> " not found")])
            }
          }
          Loaded(
            Watched(
              cell_new(WatchState(
                value: v,
                paths:,
                stamps: before,
                next_check: monotonic_ms() + watch_interval_ms,
                reload:,
                name: b.meta.name,
                generation: 1,
                last_reload: None,
                last_rejected: None,
                hooks: [],
                next_hook: 0,
                accepted: False,
              )),
            ),
          )
        }
      }
    },
  )
}

/// The current content of a watched file input: rereads the file when it
/// changed since the last look (at most once a second). See `reload_watch`.
///
/// Read it on every use rather than once at startup: a TLS context, an HTTP
/// client or a pool built once from it keeps the old content. To rebuild
/// such a thing when the file changes, use `on_change`.
pub fn current(watched: Watched(a)) -> a {
  check(watched).value
}

/// Calls `hook` with the new content each time a changed file passes its
/// checks and replaces the previous content, never for a change that is
/// rejected. Returns a function that unregisters the hook.
///
/// While a hook is registered, a background check looks at the files once
/// a second, so hooks run without the app reading the value: in a process
/// of its own on Erlang, from a timer on JavaScript (one that does not keep
/// the process alive). A change that `current` or `reload_status` finds
/// first runs the hooks in the caller's process. Hooks run one after
/// another, in the order they were registered. A hook that panics or
/// raises is reported on stderr by input name and error kind only, and the
/// other hooks still run; the new content stays current either way.
///
/// ```gleam
/// let cancel =
///   docuconf.on_change(config.upstream_ca, fn(ca) {
///     process.send(client, RebuildWith(ca))
///   })
/// ```
pub fn on_change(watched: Watched(a), hook: fn(a) -> Nil) -> fn() -> Nil {
  let state =
    cell_update(watched.cell, fn(s) {
      WatchState(
        ..s,
        hooks: list.append(s.hooks, [#(s.next_hook, hook)]),
        next_hook: s.next_hook + 1,
        accepted: False,
      )
    })
  let id = state.next_hook - 1
  // The first hook ever registered starts the background check.
  case id {
    0 ->
      start_ticker(watch_interval_ms, fn() {
        let state =
          cell_update(watched.cell, fn(s) {
            case s.hooks {
              [] -> WatchState(..s, accepted: False)
              _ -> refresh(s)
            }
          })
        notify(state)
      })
    _ -> Nil
  }
  fn() {
    let _ =
      cell_update(watched.cell, fn(s) {
        WatchState(
          ..s,
          hooks: list.filter(s.hooks, fn(h) { h.0 != id }),
          accepted: False,
        )
      })
    Nil
  }
}

/// The input's generation, its last accepted reload and its last rejected
/// change, after looking at the files as `current` does. Nothing in it
/// holds content, so it can be served by a health check:
///
/// ```gleam
/// let status = docuconf.reload_status(config.serving_tls)
/// // status.generation, status.last_reload, status.last_rejected
/// ```
pub fn reload_status(watched: Watched(a)) -> ReloadStatus {
  let state = check(watched)
  ReloadStatus(
    generation: state.generation,
    last_reload: state.last_reload,
    last_rejected: state.last_rejected,
  )
}

fn check(watched: Watched(a)) -> WatchState(a) {
  let state = cell_update(watched.cell, refresh)
  notify(state)
  state
}

// Runs the hooks outside the cell, so a hook may read the value itself.
fn notify(state: WatchState(a)) -> Nil {
  case state.accepted {
    False -> Nil
    True ->
      list.each(state.hooks, fn(h) {
        case rescue(fn() { h.1(state.value) }) {
          Ok(Nil) -> Nil
          Error(kind) ->
            print_error(
              "docuconf: warning: an on_change hook of file input "
              <> state.name
              <> " failed: "
              <> kind,
            )
        }
      })
  }
}

fn refresh(state: WatchState(a)) -> WatchState(a) {
  let state = WatchState(..state, accepted: False)
  let now = monotonic_ms()
  case now < state.next_check {
    True -> state
    False -> {
      let state = WatchState(..state, next_check: now + watch_interval_ms)
      let stamps = list.map(state.paths, stamp)
      case stamps == state.stamps {
        True -> state
        False ->
          case state.reload() {
            Ok(#(value, stamps)) ->
              WatchState(
                ..state,
                value:,
                stamps:,
                generation: state.generation + 1,
                last_reload: Some(now_unix_ms()),
                last_rejected: None,
                accepted: True,
              )
            Error(problems) -> {
              list.each(problems, fn(p) {
                print_error(
                  "docuconf: warning: changed file input "
                  <> state.name
                  <> " rejected, keeping the previous content: ["
                  <> code_to_string(p.0)
                  <> "] "
                  <> p.1,
                )
              })
              let rejected =
                RejectedReload(
                  time: now_unix_ms(),
                  input: state.name,
                  codes: list.unique(list.map(problems, fn(p) { p.0 })),
                )
              // Not tried again until the files change again.
              WatchState(..state, stamps:, last_rejected: Some(rejected))
            }
          }
      }
    }
  }
}

fn watch_paths(type_: String, path: String) -> List(String) {
  case type_ {
    "tls" -> [path <> "/tls.crt", path <> "/tls.key", path <> "/ca.crt"]
    _ -> [path]
  }
}

type Cell(a)

@external(erlang, "docuconf_ffi", "cell_new")
@external(javascript, "./docuconf_ffi.mjs", "cell_new")
fn cell_new(value: a) -> Cell(a)

// Replaces the cell's value with f(value) and returns it; on Erlang the
// cell is a process, so concurrent callers update it one at a time.
@external(erlang, "docuconf_ffi", "cell_update")
@external(javascript, "./docuconf_ffi.mjs", "cell_update")
fn cell_update(cell: Cell(a), f: fn(a) -> a) -> a

@external(erlang, "docuconf_ffi", "monotonic_ms")
@external(javascript, "./docuconf_ffi.mjs", "monotonic_ms")
fn monotonic_ms() -> Int

@external(erlang, "docuconf_ffi", "now_unix_ms")
@external(javascript, "./docuconf_ffi.mjs", "now_unix_ms")
fn now_unix_ms() -> Int

// Calls f every interval_ms, for as long as the program runs; an error in
// f is ignored. On JavaScript the timer does not keep the process alive.
@external(erlang, "docuconf_ffi", "start_ticker")
@external(javascript, "./docuconf_ffi.mjs", "start_ticker")
fn start_ticker(interval_ms: Int, f: fn() -> Nil) -> Nil

// Runs f; when it panics or raises, returns the kind of error (such as
// "panic" or "badarith"), never its message or values.
@external(erlang, "docuconf_ffi", "rescue")
@external(javascript, "./docuconf_ffi.mjs", "rescue")
fn rescue(f: fn() -> Nil) -> Result(Nil, String)

// Size, modification time and inode, following symlinks; "absent" when the
// file cannot be read.
@external(erlang, "docuconf_ffi", "file_stamp")
@external(javascript, "./docuconf_ffi.mjs", "file_stamp")
fn stamp(path: String) -> String

/// The file must be present.
pub fn file_required(b: FileBuilder(a)) -> File(a) {
  File(meta: FileMeta(..b.meta, required: True), load: fn(path, ctx) {
    case check_file(b, path, ctx) {
      Missing -> Error([#(FileMissing, path <> " not found")])
      Failed(ps) -> Error(ps)
      Loaded(v) -> Ok(v)
    }
  })
}

/// `file_required`, for a file input a `requiredIf` condition makes required
/// at this boot (SPEC §4.2.1), as contract-first mode reads it: a missing
/// file's message ends with `, and is required when TLS_ENABLED is true`.
@internal
pub fn file_required_when(b: FileBuilder(a), condition: String) -> File(a) {
  File(meta: FileMeta(..b.meta, required: True), load: fn(path, ctx) {
    case check_file(b, path, ctx) {
      Missing ->
        Error([
          #(
            FileMissing,
            path <> " not found, and is required when " <> condition,
          ),
        ])
      Failed(ps) -> Error(ps)
      Loaded(v) -> Ok(v)
    }
  })
}

/// The file may be absent; it is then `None`.
pub fn file_optional(b: FileBuilder(a)) -> File(Option(a)) {
  File(meta: b.meta, load: fn(path, ctx) {
    case check_file(b, path, ctx) {
      Missing -> Ok(None)
      Failed(ps) -> Error(ps)
      Loaded(v) -> Ok(Some(v))
    }
  })
}

fn check_file(b: FileBuilder(a), path: String, ctx: Context) -> Loaded(a) {
  case file_info(path) {
    Error("enoent") -> Missing
    Error(why) -> Failed([unreadable(path, why)])
    Ok(#(kind, size)) ->
      case b.meta.type_, kind {
        "tls", "directory" -> b.load(path, b.opts, ctx)
        "tls", _ ->
          Failed([
            #(
              FileMalformed,
              path <> " must be a directory holding tls.crt and tls.key",
            ),
          ])
        _, "directory" ->
          Failed([#(FileMalformed, path <> " is a directory, expected a file")])
        _, _ ->
          case b.meta.max_size {
            Some(max) if size > max ->
              Failed([
                #(
                  FileTooLarge,
                  path
                    <> " is "
                    <> int.to_string(size)
                    <> " bytes, more than maxSize "
                    <> int.to_string(max),
                ),
              ])
            _ -> b.load(path, b.opts, ctx)
          }
      }
  }
}

fn unreadable(path: String, why: String) -> Problem {
  let hint = case why {
    "eacces" ->
      "; a non-root container needs the pod's fsGroup set to read 0400 secret volumes"
    _ -> ""
  }
  #(FileUnreadable, path <> " cannot be read (" <> why <> ")" <> hint)
}

fn read_text(path: String, next: fn(String) -> Loaded(a)) -> Loaded(a) {
  case read_file(path) {
    Error(why) -> Failed([unreadable(path, why)])
    Ok(bits) ->
      case bit_array.to_string(bits) {
        Ok(text) -> next(text)
        Error(Nil) ->
          Failed([#(FileMalformed, path <> " is not valid UTF-8 text")])
      }
  }
}

fn strip_bom(s: String) -> String {
  case s {
    "\u{FEFF}" <> rest -> rest
    _ -> s
  }
}

fn load_tls(dir: String, opts: FileOpts, ctx: Context) -> Loaded(Tls) {
  let crt = dir <> "/tls.crt"
  let key = dir <> "/tls.key"
  let ca = dir <> "/ca.crt"
  let read = fn(path) {
    case read_file(path) {
      Ok(bits) ->
        case bit_array.to_string(bits) {
          Ok(text) -> Ok(text)
          Error(Nil) -> Error(#(CertificateInvalid, path <> " is not PEM text"))
        }
      Error("enoent") -> Error(#(FileMissing, path <> " not found"))
      Error(why) -> Error(unreadable(path, why))
    }
  }
  let crt_text = read(crt)
  let key_text = read(key)
  let ca_text = case opts.require_ca {
    True -> read(ca)
    False -> Ok("")
  }
  case crt_text, key_text, ca_text {
    Ok(c), Ok(k), Ok(a) -> {
      let min_s = case opts.min_remaining {
        Some(d) -> duration.to_seconds(d)
        None -> 0
      }
      case
        tls_check(c, k, a, opts.dns_names, opts.key_algorithms, min_s, ctx.now)
      {
        [] ->
          Loaded(
            Tls(dir, crt, key, case opts.require_ca {
              True -> Some(ca)
              False -> None
            }),
          )
        problems ->
          Failed(list.map(problems, fn(p) { #(code_from_string(p.0), p.1) }))
      }
    }
    _, _, _ ->
      Failed(
        list.filter_map([crt_text, key_text, ca_text], fn(r) {
          case r {
            Error(p) -> Ok(p)
            Ok(_) -> Error(Nil)
          }
        }),
      )
  }
}

// ---- specs ------------------------------------------------------------------

type Context {
  Context(
    env: Dict(String, String),
    file_root: Option(String),
    now: Int,
    /// The time `at_time` fixed, if any; a reload reads the clock otherwise.
    clock: Option(Int),
    /// Every declared variable name and path_env, for typo hints.
    declared: List(String),
    layers: Dict(String, Layer),
  )
}

/// A whole declaration, producing a value of type `a`.
///
/// A spec is a list of inputs plus a function that builds the value from
/// them. The list never depends on the environment: `contract`,
/// `check_declaration` and `flag_warnings` read it without running any of
/// your code, and `load_with` calls the build function once, with real
/// values, only when every input passed.
pub opaque type Spec(a) {
  Spec(inputs: List(Input), build: fn(Values) -> a)
}

type Input {
  Input(
    meta: Meta,
    key: String,
    read: fn(Context) -> Result(Dynamic, List(Violation)),
  )
}

/// The loaded values of a spec's inputs, handed to `build`. Read one by
/// calling the handle that `env`, `file` or `include` bound: `port(v)`.
pub opaque type Values {
  Values(values: Dict(String, Dynamic))
}

/// A spec with no inputs that always produces `value`.
pub fn succeed(value: a) -> Spec(a) {
  Spec(inputs: [], build: fn(_) { value })
}

/// Ends a declaration: `make` builds your value from the loaded values,
/// reading each with its handle.
///
/// ```gleam
/// use port <- docuconf.env(docuconf.int("PORT", "HTTP port") |> docuconf.default(8080))
/// use v <- docuconf.build
/// Config(port: port(v))
/// ```
///
/// `make` runs once, at load time, after every input loaded and passed its
/// checks. It never runs while exporting the contract, so it may use the
/// values freely.
pub fn build(make: fn(Values) -> a) -> Spec(a) {
  Spec(inputs: [], build: make)
}

/// Declares an environment variable: `use port <- docuconf.env(var)`.
///
/// `port` is a handle, a `fn(Values) -> a`, not the value itself: call it
/// inside `build` to read the value. Because the handle carries no value,
/// the rest of the declaration cannot depend on what the environment holds,
/// and the exported contract lists every variable your app reads.
///
/// `var` must be finished: if the compiler expected `Var(a)` but found
/// `VarBuilder(a)`, end it with `required`, `optional` or `default`.
pub fn env(var: Var(a), next: fn(fn(Values) -> a) -> Spec(b)) -> Spec(b) {
  let key = "var " <> var.meta.name
  let rest = next(handle(key))
  Spec(
    inputs: [
      Input(meta: VarInput(var.meta), key:, read: fn(ctx) {
        read_env(var, ctx)
        |> result.map(to_dynamic)
      }),
      ..rest.inputs
    ],
    build: rest.build,
  )
}

/// Declares a file input: `use tls <- docuconf.file(input)`. Like `env`, it
/// binds a handle to call inside `build`.
pub fn file(input: File(a), next: fn(fn(Values) -> a) -> Spec(b)) -> Spec(b) {
  let key = "file " <> input.meta.name
  let rest = next(handle(key))
  Spec(
    inputs: [
      Input(meta: FileInput(input.meta), key:, read: fn(ctx) {
        let m = input.meta
        case input.load(resolve_path(m, ctx), ctx) {
          Ok(v) -> Ok(to_dynamic(v))
          Error(ps) ->
            Error(list.map(ps, fn(p) { Violation(m.name, FileKind, p.0, p.1) }))
        }
      }),
      ..rest.inputs
    ],
    build: rest.build,
  )
}

/// Declares every input of another spec, and binds a handle to its value:
/// `use cache <- docuconf.include(cache_spec())`. Use it to split a large
/// declaration into parts.
pub fn include(spec: Spec(a), next: fn(fn(Values) -> a) -> Spec(b)) -> Spec(b) {
  let rest = next(spec.build)
  Spec(inputs: list.append(spec.inputs, rest.inputs), build: rest.build)
}

/// Transforms the value a spec produces.
pub fn map_spec(spec: Spec(a), with f: fn(a) -> b) -> Spec(b) {
  Spec(inputs: spec.inputs, build: fn(v) { f(spec.build(v)) })
}

fn handle(key: String) -> fn(Values) -> a {
  fn(values: Values) {
    case dict.get(values.values, key) {
      Ok(v) -> from_dynamic(v)
      Error(Nil) ->
        panic as {
          "docuconf: the handle for "
          <> key
          <> " was used with the values of another spec; call handles only inside the build function of the spec that declared them"
        }
    }
  }
}

fn read_env(var: Var(a), ctx: Context) -> Result(a, List(Violation)) {
  let m = var.meta
  let from_env = case list.key_find(m.fields, "encoding") {
    Ok(json.String("indexed")) ->
      case indexed_items(ctx.env, m.name) {
        Ok([]) -> Ok(None)
        Ok(items) -> Ok(Some(Items(items)))
        Error(missing) ->
          Error(#(
            InvalidType,
            "items must be numbered from "
              <> m.name
              <> "__0 with no gap, but "
              <> m.name
              <> "__"
              <> int.to_string(missing)
              <> " is not set",
          ))
      }
    _ ->
      case dict.get(ctx.env, m.name) {
        // SPEC §5: empty means unset for every type but string.
        Ok("") if m.type_ != "string" -> Ok(None)
        Ok(s) -> Ok(Some(Text(s)))
        Error(Nil) -> Ok(None)
      }
  }
  // The environment wins; a layer only fills in a variable it leaves unset.
  let raw = case from_env, dict.get(ctx.layers, m.name) {
    Ok(None), Ok(LayerText("")) if m.type_ != "string" -> Ok(None)
    Ok(None), Ok(LayerText(s)) -> Ok(Some(Text(s)))
    Ok(None), Ok(LayerItems(items)) -> Ok(Some(Items(items)))
    _, Ok(LayerInvalid(msg)) -> Error(#(InvalidType, msg))
    _, _ -> from_env
  }
  case raw {
    Error(#(code, msg)) -> Error([Violation(m.name, VarKind, code, msg)])
    Ok(raw) ->
      case read_var(var, raw) {
        Ok(v) -> Ok(v)
        Error(#(MissingRequired as code, msg)) -> {
          let hint = case typo_of(m.name, ctx.env, ctx.declared) {
            Ok(typo) -> " (" <> typo <> " is set: a typo?)"
            Error(Nil) -> ""
          }
          Error([Violation(m.name, VarKind, code, msg <> hint)])
        }
        Error(#(code, msg)) ->
          Error([Violation(m.name, VarKind, code, shown(m, raw, msg))])
      }
  }
}

// The items of an indexed list, NAME__0, NAME__1, ... (SPEC §5). The list
// is present when any NAME__<n> is set, where <n> is a decimal index with no
// leading zero; other suffixes such as NAME__HOST are not items. Items must
// run from 0 with no gap: otherwise this returns the first missing index.
fn indexed_items(
  env: Dict(String, String),
  name: String,
) -> Result(List(String), Int) {
  let prefix = name <> "__"
  let count =
    dict.fold(env, 0, fn(count, key, _) {
      case string.starts_with(key, prefix) {
        False -> count
        True ->
          case list_index(string.drop_start(key, string.length(prefix))) {
            Ok(i) if i >= count -> i + 1
            _ -> count
          }
      }
    })
  collect_items(env, prefix, 0, count, [])
}

fn collect_items(
  env: Dict(String, String),
  prefix: String,
  i: Int,
  count: Int,
  acc: List(String),
) -> Result(List(String), Int) {
  case i < count {
    False -> Ok(list.reverse(acc))
    True ->
      case dict.get(env, prefix <> int.to_string(i)) {
        Ok(item) -> collect_items(env, prefix, i + 1, count, [item, ..acc])
        Error(Nil) -> Error(i)
      }
  }
}

// Parses an item index: ASCII digits with no leading zero.
fn list_index(suffix: String) -> Result(Int, Nil) {
  let digits =
    suffix != ""
    && string.to_utf_codepoints(suffix)
    |> list.all(fn(c) {
      let c = string.utf_codepoint_to_int(c)
      c >= 0x30 && c <= 0x39
    })
  case digits, string.starts_with(suffix, "0") && suffix != "0" {
    True, False -> int.parse(suffix)
    _, _ -> Error(Nil)
  }
}

fn read_var(var: Var(a), raw: Option(Raw)) -> Result(a, Problem) {
  case var.meta.secret, raw {
    True, Some(Text(value)) ->
      case injector_scheme(value) {
        Ok(scheme) ->
          Error(#(
            InvalidType,
            "holds an unresolved "
              <> scheme
              <> " reference; the injector that should resolve it did not run",
          ))
        Error(Nil) -> var.read(raw)
      }
    _, _ -> var.read(raw)
  }
}

// SPEC §4.5.1 and §11.2: platforms inject secrets (Bank-Vaults vault-env,
// `op run`, vals) before the process starts. A secret that still holds a
// reference means the injector did not run. The message names the scheme,
// never the value.
fn injector_scheme(value: String) -> Result(String, Nil) {
  list.find(["vault:", "op://", "ref+"], string.starts_with(value, _))
}

fn shown(m: VarMeta, raw: Option(Raw), msg: String) -> String {
  let newline = case raw {
    Some(Text(r)) ->
      case string.ends_with(r, "\n") {
        True -> " (the value ends with a newline)"
        False -> ""
      }
    _ -> ""
  }
  case m.secret, raw {
    False, Some(Text(r)) -> json.quote(r) <> " " <> msg <> newline
    _, _ -> msg <> newline
  }
}

fn resolve_path(m: FileMeta, ctx: Context) -> String {
  let path = case m.path_env {
    Some(name) ->
      case dict.get(ctx.env, name) {
        Ok(p) if p != "" -> p
        _ -> m.path
      }
    None -> m.path
  }
  case ctx.file_root, path {
    Some(root), "/" <> _ if root != "" -> root <> path
    _, _ -> path
  }
}

fn metas(spec: Spec(a)) -> List(Meta) {
  list.map(spec.inputs, fn(i) { i.meta })
}

// ---- loading ----------------------------------------------------------------

/// Options for `load_with`; start from `options()`.
pub opaque type Options {
  Options(
    env: Option(Dict(String, String)),
    file_root: Option(String),
    now: Option(Int),
    termination_log: Option(String),
    write_termination_log: Bool,
    on_warning: Option(fn(String) -> Nil),
    layers: Dict(String, Layer),
    violations: List(Violation),
  )
}

/// A variable's value from a layer below the environment (a config-file
/// overlay, SPEC §4.7), as contract-first mode reads it: the wire string,
/// the items of a list, or why the overlay's value cannot be one.
@internal
pub type Layer {
  LayerText(String)
  LayerItems(List(String))
  LayerInvalid(String)
}

/// Values a variable takes when the environment does not set it, checked
/// like environment values, and violations found while reading them.
@internal
pub fn with_layers(
  o: Options,
  layers: Dict(String, Layer),
  violations: List(Violation),
) -> Options {
  Options(..o, layers:, violations:)
}

/// The environment `load_with` reads with these options.
@internal
pub fn environment(o: Options) -> Dict(String, String) {
  option.lazy_unwrap(o.env, envoy.all)
}

/// The file root `load_with` uses with these options and environment.
@internal
pub fn file_root(o: Options, env: Dict(String, String)) -> Option(String) {
  case o.file_root {
    Some(r) -> Some(r)
    None -> option.from_result(dict.get(env, "DOCUCONF_FILE_ROOT"))
  }
}

/// Reads a file's bytes; the error is the system's reason, such as `enoent`.
@internal
pub fn read_bytes(path: String) -> Result(BitArray, String) {
  read_file(path)
}

/// The default options: read the process environment, write the
/// termination log, print warnings to stderr.
pub fn options() -> Options {
  Options(None, None, None, None, True, None, dict.new(), [])
}

/// Reads this map instead of the process environment, for tests. The
/// process environment is then never read: `DOCUCONF_FILE_ROOT` comes from
/// this map, no termination log is written unless `with_termination_log`
/// names one, and warnings are dropped unless `on_warning` takes them.
pub fn with_env(o: Options, env: Dict(String, String)) -> Options {
  Options(..o, env: Some(env))
}

/// Prefixed to every absolute file path (default `DOCUCONF_FILE_ROOT`).
pub fn with_file_root(o: Options, root: String) -> Options {
  Options(..o, file_root: Some(root))
}

/// The current time, in Unix seconds, for certificate checks (tests).
pub fn at_time(o: Options, unix_seconds: Int) -> Options {
  Options(..o, now: Some(unix_seconds))
}

/// Where to write violations (default `DOCUCONF_TERMINATION_LOG`, else
/// `/dev/termination-log` when it exists).
pub fn with_termination_log(o: Options, path: String) -> Options {
  Options(..o, termination_log: Some(path), write_termination_log: True)
}

/// Writes no termination log.
pub fn without_termination_log(o: Options) -> Options {
  Options(..o, write_termination_log: False)
}

/// Receives each boot warning (a deprecated variable that is set, a secret
/// ending with a newline, list items with spaces around them, a set
/// variable whose name looks like a typo of a declared one), instead of
/// stderr. Warnings never contain values.
pub fn on_warning(o: Options, handler: fn(String) -> Nil) -> Options {
  Options(..o, on_warning: Some(handler))
}

/// Loads from the process environment and the declared files.
pub fn load(spec: Spec(a)) -> Result(a, Error) {
  load_with(spec, options())
}

/// Loads from the process environment and the declared files, or prints
/// every problem to stderr and exits with status 1, on both targets:
///
/// ```gleam
/// pub fn main() {
///   let config = docuconf.load_or_exit(config.spec())
///   // ...
/// }
/// ```
///
/// The report is also written to the termination log (see
/// `with_termination_log`).
pub fn load_or_exit(spec: Spec(a)) -> a {
  load_with_or_exit(spec, options())
}

/// `load_or_exit` with options.
pub fn load_with_or_exit(spec: Spec(a), options: Options) -> a {
  case load_with(spec, options) {
    Ok(value) -> value
    Error(error) -> {
      print_error(describe(error))
      exit(1)
    }
  }
}

/// Loads with options; see `options`.
pub fn load_with(spec: Spec(a), options: Options) -> Result(a, Error) {
  let metas = metas(spec)
  let isolated = option.is_some(options.env)
  let env = option.lazy_unwrap(options.env, envoy.all)
  case declaration_problems(metas) {
    [_, ..] as problems -> {
      let error = InvalidDeclaration(problems)
      write_log(describe(error), options, isolated)
      Error(error)
    }
    [] -> {
      let declared = declared_names(metas)
      let ctx =
        Context(
          env:,
          file_root: file_root(options, env),
          now: option.lazy_unwrap(options.now, now_unix),
          clock: options.now,
          declared:,
          layers: options.layers,
        )
      let warn = case options.on_warning, isolated {
        Some(handler), _ -> handler
        None, False -> fn(w) { print_error("docuconf: warning: " <> w) }
        None, True -> fn(_) { Nil }
      }
      list.each(boot_warnings(metas, env, declared, ctx.file_root), warn)
      let #(values, violations) =
        list.fold(
          spec.inputs,
          #(dict.new(), options.violations),
          fn(acc, input) {
            case input.read(ctx) {
              Ok(v) -> #(dict.insert(acc.0, input.key, v), acc.1)
              Error(vs) -> #(acc.0, list.append(acc.1, vs))
            }
          },
        )
      case violations {
        [] -> Ok(spec.build(Values(values)))
        _ -> {
          let error = InvalidConfig(sort_violations(violations))
          write_log(describe(error), options, isolated)
          Error(error)
        }
      }
    }
  }
}

fn declared_names(metas: List(Meta)) -> List(String) {
  list.flat_map(metas, fn(m) {
    case m {
      VarInput(v) -> [v.name]
      FileInput(f) -> option.values([f.path_env])
    }
  })
}

fn sort_violations(vs: List(Violation)) -> List(Violation) {
  list.sort(vs, fn(a, b) {
    case a.kind, b.kind {
      VarKind, FileKind -> order.Lt
      FileKind, VarKind -> order.Gt
      _, _ -> string.compare(a.input, b.input)
    }
  })
}

/// The warnings `load_with` would print for these options, without loading:
/// for a test that checks a deployment's environment for typos.
pub fn warnings(spec: Spec(a), options: Options) -> List(String) {
  let metas = metas(spec)
  let env = option.lazy_unwrap(options.env, envoy.all)
  boot_warnings(metas, env, declared_names(metas), file_root(options, env))
}

fn boot_warnings(
  metas: List(Meta),
  env: Dict(String, String),
  declared: List(String),
  root: Option(String),
) -> List(String) {
  let per_var =
    list.flat_map(metas, fn(m) {
      case m {
        VarInput(v) ->
          list.flatten([
            case v.deprecated, is_set(v, env) {
              Some(msg), True -> [
                deprecation_warning(v.name, msg, v.replaced_by),
              ]
              _, _ -> []
            },
            case v.secret, dict.get(env, v.name) {
              True, Ok(raw) ->
                case string.ends_with(raw, "\n") {
                  True -> [
                    v.name
                    <> " ends with a newline; secrets created with --from-file often do (values are never trimmed)",
                  ]
                  False -> []
                }
              _, _ -> []
            },
            spaced_items(v, env),
          ])
        FileInput(f) ->
          case f.deprecated {
            Some(msg) -> {
              let ctx = Context(env, root, 0, None, [], dict.new())
              case file_info(resolve_path(f, ctx)) {
                Ok(_) -> [deprecation_warning(f.name, msg, f.replaced_by)]
                Error(_) -> []
              }
            }
            None -> []
          }
      }
    })
  let typos =
    dict.keys(env)
    |> list.sort(string.compare)
    |> list.filter_map(fn(name) {
      case list.contains(declared, name) {
        True -> Error(Nil)
        False ->
          case closest(name, declared) {
            Ok(match) ->
              Ok(
                name
                <> " is set but not declared; did you mean "
                <> match
                <> "?",
              )
            Error(Nil) -> Error(Nil)
          }
      }
    })
  list.append(per_var, typos)
}

// SPEC §4.2: names the input and the message, never the value.
fn deprecation_warning(
  name: String,
  message: String,
  replaced_by: Option(String),
) -> String {
  name
  <> " is deprecated: "
  <> message
  <> case replaced_by {
    Some(r) -> " (replaced by " <> r <> ")"
    None -> ""
  }
}

// Whether the environment sets a variable: a non-empty value (an empty one
// is unset, SPEC §5, except for a string), or any item of an indexed list.
fn is_set(v: VarMeta, env: Dict(String, String)) -> Bool {
  case list.key_find(v.fields, "encoding"), dict.get(env, v.name) {
    Ok(json.String("indexed")), _ ->
      dict.get(env, v.name <> "__0") |> result.is_ok
    _, Ok("") -> v.type_ == "string"
    _, Ok(_) -> True
    _, Error(Nil) -> False
  }
}

// A csv list whose items have spaces around them: `a, b` yields " b",
// which is rarely what was meant (items are never trimmed).
fn spaced_items(v: VarMeta, env: Dict(String, String)) -> List(String) {
  case
    list.key_find(v.fields, "encoding"),
    list.key_find(v.fields, "separator"),
    dict.get(env, v.name)
  {
    Ok(json.String("csv")), Ok(json.String(sep)), Ok(raw) if sep != "" -> {
      let spaced =
        string.split(raw, sep)
        |> list.index_map(fn(item, i) { #(item, i + 1) })
        |> list.filter(fn(pair) { string.trim(pair.0) != pair.0 })
        |> list.map(fn(pair) { int.to_string(pair.1) })
      case spaced {
        [] -> []
        _ -> [
          v.name
          <> ": item "
          <> string.join(spaced, ", ")
          <> " has spaces around it; list items are not trimmed",
        ]
      }
    }
    _, _, _ -> []
  }
}

// Variables every process has, never reported as typos.
const os_vars = [
  "HOME", "PATH", "USER", "SHELL", "TERM", "LANG", "PWD", "OLDPWD", "HOSTNAME",
  "SHLVL", "LOGNAME", "TMPDIR", "TZ", "MAIL", "EDITOR", "DISPLAY", "LC_ALL", "_",
]

// The declared name `name` is probably a typo of: within edit distance 2
// (1 for names of 4 characters or fewer), and not an item of an indexed
// list.
fn closest(name: String, declared: List(String)) -> Result(String, Nil) {
  case list.contains(os_vars, name) || string.contains(name, "__") {
    True -> Error(Nil)
    False ->
      declared
      |> list.filter_map(fn(d) {
        let limit = case string.length(d) <= 4 {
          True -> 1
          False -> 2
        }
        let distance = edit_distance(name, d)
        case distance <= limit {
          True -> Ok(#(distance, d))
          False -> Error(Nil)
        }
      })
      |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
      |> list.first
      |> result.map(fn(pair) { pair.1 })
  }
}

// The undeclared variable that is set and looks like a typo of `name`.
fn typo_of(
  name: String,
  env: Dict(String, String),
  declared: List(String),
) -> Result(String, Nil) {
  dict.keys(env)
  |> list.sort(string.compare)
  |> list.find(fn(key) {
    !list.contains(declared, key) && closest(key, [name]) == Ok(name)
  })
}

fn edit_distance(a: String, b: String) -> Int {
  let b = string.to_graphemes(b)
  let first =
    int.range(from: list.length(b), to: -1, with: [], run: list.prepend)
  let last =
    list.index_fold(string.to_graphemes(a), first, fn(prev, ca, i) {
      distance_row(ca, b, prev, [i + 1])
    })
  let assert Ok(d) = list.last(last)
  d
}

// One row of the Levenshtein table: `prev` is the previous row, `row` the
// new row so far, reversed.
fn distance_row(
  ca: String,
  b: List(String),
  prev: List(Int),
  row: List(Int),
) -> List(Int) {
  case b, prev, row {
    [cb, ..b_rest], [diag, above, ..prev_rest], [left, ..] -> {
      let cost = case ca == cb {
        True -> 0
        False -> 1
      }
      let best = int.min(int.min(left + 1, above + 1), diag + cost)
      distance_row(ca, b_rest, [above, ..prev_rest], [best, ..row])
    }
    _, _, _ -> list.reverse(row)
  }
}

fn write_log(message: String, options: Options, isolated: Bool) -> Nil {
  case options.write_termination_log {
    False -> Nil
    True -> {
      let target = case options.termination_log, isolated {
        Some(p), _ -> Some(p)
        // with_env: the process environment and the real
        // /dev/termination-log are left alone.
        None, True -> None
        None, False ->
          case envoy.get("DOCUCONF_TERMINATION_LOG") {
            Ok(p) if p != "" -> Some(p)
            _ ->
              case file_exists("/dev/termination-log") {
                True -> Some("/dev/termination-log")
                False -> None
              }
          }
      }
      case target {
        // Kubernetes reads at most 4096 bytes.
        Some(path) -> {
          let _ = write_file(path, truncate_bytes(message, 4000))
          Nil
        }
        None -> Nil
      }
    }
  }
}

// The longest prefix of `s` of at most `max` bytes in UTF-8 that does not
// split a character.
fn truncate_bytes(s: String, max: Int) -> String {
  case utf8_size(s) <= max {
    True -> s
    False ->
      string.to_utf_codepoints(s)
      |> list.fold_until(#([], 0), fn(acc, c) {
        let size = utf8_size(string.from_utf_codepoints([c]))
        case acc.1 + size > max {
          True -> list.Stop(acc)
          False -> list.Continue(#([c, ..acc.0], acc.1 + size))
        }
      })
      |> fn(acc) { string.from_utf_codepoints(list.reverse(acc.0)) }
  }
}

fn utf8_size(s: String) -> Int {
  bit_array.byte_size(bit_array.from_string(s))
}

// ---- declaration checks -----------------------------------------------------

const reserved_dirs = [
  "/", "/app", "/bin", "/boot", "/dev", "/etc", "/etc/pki", "/etc/ssl",
  "/etc/ssl/certs", "/home", "/lib", "/lib64", "/opt", "/proc", "/root", "/run",
  "/sbin", "/srv", "/sys", "/tmp", "/usr", "/usr/lib", "/usr/local",
  "/usr/share", "/var", "/var/lib", "/var/run",
]

/// Problems with the declaration itself; empty when it is valid.
///
/// Run it from a test, so a broken declaration fails CI rather than boot:
/// `assert docuconf.check_declaration(config.spec()) == []`.
pub fn check_declaration(spec: Spec(a)) -> List(String) {
  declaration_problems(metas(spec))
}

/// The most characters (Unicode code points) details may have (SPEC §4.2).
const max_details = 4000

fn details_problems(details: Option(String)) -> List(String) {
  case details {
    None -> []
    Some(d) -> {
      let n = list.length(string.to_utf_codepoints(d))
      case string.trim(d) == "", n > max_details {
        True, _ -> ["details must not be blank"]
        False, True -> [
          "details are "
          <> int.to_string(n)
          <> " characters; at most "
          <> int.to_string(max_details)
          <> " are allowed",
        ]
        False, False -> []
      }
    }
  }
}

/// The most characters (Unicode code points) a deprecation message may
/// have (SPEC §4.2).
const max_deprecation = 500

fn deprecation_problems(
  message: Option(String),
  replaced_by: Option(String),
  required: Bool,
) -> List(String) {
  case message {
    None ->
      when(
        option.is_some(replaced_by),
        "replaced_by needs deprecated: say why the input is going away",
      )
    Some(m) ->
      list.flatten([
        when(
          string.trim(m) == "",
          "the deprecated message must say what to use instead, or why the input is going away",
        ),
        when(
          char_count(m) > max_deprecation,
          "the deprecated message is "
            <> int.to_string(char_count(m))
            <> " characters; at most "
            <> int.to_string(max_deprecation)
            <> " are allowed",
        ),
        when(
          required,
          "a required input cannot be deprecated: deprecating it asks the platform to stop setting it",
        ),
        case replaced_by {
          Some(r) ->
            when(string.trim(r) == "", "replaced_by must name an input")
          None -> []
        },
      ])
  }
}

fn declaration_problems(metas: List(Meta)) -> List(String) {
  let vars =
    list.filter_map(metas, fn(m) {
      case m {
        VarInput(v) -> Ok(v)
        _ -> Error(Nil)
      }
    })
  let files =
    list.filter_map(metas, fn(m) {
      case m {
        FileInput(f) -> Ok(f)
        _ -> Error(Nil)
      }
    })
  let var_names = list.map(vars, fn(v) { v.name })
  let var_problems =
    list.flat_map(vars, fn(v) {
      list.flatten([
        when(!env_name(v.name), "name must match ^[A-Z][A-Z0-9_]*$"),
        when(
          string.length(v.description) < 5,
          "description is required and must be at least 5 characters",
        ),
        details_problems(v.details),
        when(v.secret && v.examples != [], "a secret must not have examples"),
        deprecation_problems(v.deprecated, v.replaced_by, v.required),
        v.problems,
      ])
      |> list.map(fn(p) { "variable " <> v.name <> ": " <> p })
    })
  let file_problems =
    list.flat_map(files, fn(f) {
      list.flatten([
        when(
          !input_name(f.name),
          "input name must be a DNS label of at most 42 characters",
        ),
        when(
          string.length(f.description) < 5,
          "description is required and must be at least 5 characters",
        ),
        details_problems(f.details),
        deprecation_problems(f.deprecated, f.replaced_by, f.required),
        when(!abs_path(f.path), "path must be absolute and normalised"),
        case f.path_env {
          Some(e) ->
            list.flatten([
              when(!env_name(e), "path_env must match ^[A-Z][A-Z0-9_]*$"),
              when(
                list.contains(var_names, e),
                "path_env " <> e <> " must not also be declared as a variable",
              ),
            ])
          None -> []
        },
        when(
          abs_path(f.path) && list.contains(reserved_dirs, mount_dir(f)),
          "would be mounted at reserved directory " <> mount_dir(f),
        ),
        case f.type_, list.key_find(f.fields, "passwordVar") {
          "keystore", Ok(json.String(pw)) ->
            when(
              !list.any(vars, fn(v) { v.name == pw && v.secret }),
              "password_var " <> pw <> " must name a declared secret variable",
            )
          _, _ -> []
        },
        f.problems,
      ])
      |> list.map(fn(p) { "file " <> f.name <> ": " <> p })
    })
  let mounts =
    files
    |> list.filter(fn(f) { abs_path(f.path) })
    |> list.group(mount_dir)
    |> dict.to_list
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
    |> list.filter_map(fn(pair) {
      case pair.1 {
        [_, _, ..] ->
          Ok(
            "file inputs "
            <> string.join(
              list.sort(list.map(pair.1, fn(f) { f.name }), string.compare),
              ", ",
            )
            <> " share mount directory "
            <> pair.0,
          )
        _ -> Error(Nil)
      }
    })
  list.flatten([
    var_problems,
    file_problems,
    duplicates(var_names, "variable"),
    duplicates(list.map(files, fn(f) { f.name }), "file input"),
    mounts,
  ])
}

fn when(cond: Bool, problem: String) -> List(String) {
  case cond {
    True -> [problem]
    False -> []
  }
}

fn duplicates(names: List(String), what: String) -> List(String) {
  names
  |> list.group(fn(n) { n })
  |> dict.to_list
  |> list.filter_map(fn(pair) {
    case pair.1 {
      [_, _, ..] -> Ok(what <> " " <> pair.0 <> " is declared more than once")
      _ -> Error(Nil)
    }
  })
  |> list.sort(string.compare)
}

fn env_name(name: String) -> Bool {
  case string.to_graphemes(name) {
    [first, ..rest] ->
      string.contains("ABCDEFGHIJKLMNOPQRSTUVWXYZ", first)
      && list.all(rest, string.contains(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_",
        _,
      ))
    [] -> False
  }
}

fn input_name(name: String) -> Bool {
  let lower = "abcdefghijklmnopqrstuvwxyz"
  case string.to_graphemes(name) {
    [first, ..rest] ->
      string.length(name) <= 42
      && string.contains(lower, first)
      && list.all(rest, string.contains(lower <> "0123456789-", _))
      && !string.ends_with(name, "-")
    [] -> False
  }
}

fn abs_path(path: String) -> Bool {
  let chars =
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/-"
  string.starts_with(path, "/")
  && string.length(path) > 1
  && list.all(string.to_graphemes(path), string.contains(chars, _))
  && !string.contains(path, "//")
  && !string.ends_with(path, "/")
  && !list.any(string.split(path, "/"), fn(seg) { seg == "." || seg == ".." })
}

fn mount_dir(f: FileMeta) -> String {
  case f.type_ {
    "tls" -> f.path
    _ ->
      case string.split(f.path, "/") |> list.reverse {
        [_, ..rest] ->
          case list.reverse(rest) |> string.join("/") {
            "" -> "/"
            d -> d
          }
        [] -> "/"
      }
  }
}

// ---- export -----------------------------------------------------------------

/// Renders the declaration as `contract.cue`. `name` is the service name (a
/// DNS label); the CUE package is the name with `-` replaced by `_`.
///
/// None of your code runs: the declaration is read from the spec alone, so
/// export needs no environment.
pub fn contract(spec: Spec(a), name name: String) -> Result(String, Error) {
  contract_with(spec, name:, package: None, app_version: None)
}

/// `contract` with the CUE package name (default: `name` with `-` replaced
/// by `_`) and `metadata.appVersion`:
/// `contract_with(spec, name: "orders", package: None, app_version: Some("1.2.3"))`.
pub fn contract_with(
  spec: Spec(a),
  name name: String,
  package package: Option(String),
  app_version app_version: Option(String),
) -> Result(String, Error) {
  let metas = metas(spec)
  let name_problems = case dns_label(name) {
    True -> []
    False -> ["service name " <> json.quote(name) <> " must be a DNS label"]
  }
  case list.append(name_problems, declaration_problems(metas)) {
    [_, ..] as problems -> Error(InvalidDeclaration(problems))
    [] -> {
      let vars =
        list.filter_map(metas, fn(m) {
          case m {
            VarInput(v) -> Ok(v)
            _ -> Error(Nil)
          }
        })
      let files =
        list.filter_map(metas, fn(m) {
          case m {
            FileInput(f) -> Ok(f)
            _ -> Error(Nil)
          }
        })
      let package = option.unwrap(package, string.replace(name, "-", "_"))
      Ok(cue.render(name, package, app_version, vars, files))
    }
  }
}

/// Writes `contract.cue` to `path`. Call it from a small module of your app
/// and run it with `gleam run -m my_app/contract`. A file that cannot be
/// written is a `WriteFailed` error, never a silent success.
pub fn write_contract(
  spec: Spec(a),
  name name: String,
  to path: String,
) -> Result(Nil, Error) {
  use text <- result.try(contract(spec, name:))
  write_file(path, text)
  |> result.map_error(fn(reason) { WriteFailed(path:, reason:) })
}

/// Checks that the committed contract at `against` is what the declaration
/// exports, for CI. `Error` holds a message with a line diff (lines starting
/// with `-` are in the file, `+` in the export), or says the file is
/// missing or the declaration invalid.
///
/// ```gleam
/// case docuconf.check_contract(config.spec(), name: "orders", against: "contract.cue") {
///   Ok(Nil) -> Nil
///   Error(diff) -> panic as diff
/// }
/// ```
pub fn check_contract(
  spec: Spec(a),
  name name: String,
  against path: String,
) -> Result(Nil, String) {
  case contract(spec, name:), read_file(path) {
    Error(e), _ -> Error(describe(e))
    Ok(_), Error(why) ->
      Error(
        "docuconf: cannot read "
        <> path
        <> " ("
        <> why
        <> "); export it with write_contract and commit it",
      )
    Ok(want), Ok(bits) ->
      case bit_array.to_string(bits) {
        Ok(have) if have == want -> Ok(Nil)
        Ok(have) ->
          Error(
            "docuconf: "
            <> path
            <> " is not what the declaration exports; export it again with write_contract:\n"
            <> line_diff(string.split(have, "\n"), string.split(want, "\n")),
          )
        Error(Nil) -> Error("docuconf: " <> path <> " is not UTF-8 text")
      }
  }
}

// A minimal line diff from the longest common subsequence: `-` lines are
// only in `old`, `+` lines only in `new`. Contracts are small.
fn line_diff(old: List(String), new: List(String)) -> String {
  diff_lines(old, new, lcs(old, new), [])
  |> list.reverse
  |> string.join("\n")
}

fn diff_lines(
  old: List(String),
  new: List(String),
  common: List(String),
  acc: List(String),
) -> List(String) {
  case old, new, common {
    [o, ..os], [n, ..ns], [c, ..cs] if o == c && n == c ->
      diff_lines(os, ns, cs, acc)
    [o, ..os], _, [c, ..] if o != c ->
      diff_lines(os, new, common, ["-" <> o, ..acc])
    _, [n, ..ns], [c, ..] if n != c ->
      diff_lines(old, ns, common, ["+" <> n, ..acc])
    [o, ..os], _, [] -> diff_lines(os, new, [], ["-" <> o, ..acc])
    [], [n, ..ns], [] -> diff_lines([], ns, [], ["+" <> n, ..acc])
    _, _, _ -> acc
  }
}

fn lcs(a: List(String), b: List(String)) -> List(String) {
  // Rows of the LCS table from the end, each a list of sequences per
  // position in b (sequences kept as lists; contracts are short).
  let empty = list.map([Nil, ..list.map(b, fn(_) { Nil })], fn(_) { [] })
  let table =
    list.fold(list.reverse(a), empty, fn(below, x) { lcs_row(x, b, below) })
  case table {
    [best, ..] -> best
    [] -> []
  }
}

fn lcs_row(
  x: String,
  b: List(String),
  below: List(List(String)),
) -> List(List(String)) {
  case b, below {
    [], _ -> [[]]
    [y, ..ys], [diag_below, ..below_rest] -> {
      let right = lcs_row(x, ys, below_rest)
      let assert [right_here, ..] = right
      let cell = case x == y {
        True -> {
          let assert [after, ..] = below_rest
          [x, ..after]
        }
        False ->
          case list.length(diag_below) >= list.length(right_here) {
            True -> diag_below
            False -> right_here
          }
      }
      [cell, ..right]
    }
    _, [] -> [[]]
  }
}

fn dns_label(name: String) -> Bool {
  let ok = "abcdefghijklmnopqrstuvwxyz0123456789-"
  name != ""
  && string.length(name) <= 63
  && list.all(string.to_graphemes(name), string.contains(ok, _))
  && !string.starts_with(name, "-")
  && !string.ends_with(name, "-")
}

/// Feature-flag-looking variable names (SPEC §10), for a build-time lint.
pub fn flag_warnings(spec: Spec(a)) -> List(String) {
  list.filter_map(metas(spec), fn(m) {
    case m {
      VarInput(v) ->
        case
          v.flag_warning
          && list.any(
            ["FF_", "FEATURE_", "FEATURE_FLAG_", "ENABLE_"],
            string.starts_with(v.name, _),
          )
        {
          True ->
            Ok(
              v.name
              <> " looks like a feature flag; flags that change without a rollout belong in a flag service (SPEC §10)",
            )
          False -> Error(Nil)
        }
      FileInput(_) -> Error(Nil)
    }
  })
}

// ---- FFI --------------------------------------------------------------------

@external(erlang, "docuconf_ffi", "json_decode")
@external(javascript, "./docuconf_ffi.mjs", "json_decode")
fn json_decode(text: String) -> Result(Dynamic, String)

@external(erlang, "docuconf_ffi", "read_file")
@external(javascript, "./docuconf_ffi.mjs", "read_file")
fn read_file(path: String) -> Result(BitArray, String)

@external(erlang, "docuconf_ffi", "file_info")
@external(javascript, "./docuconf_ffi.mjs", "file_info")
fn file_info(path: String) -> Result(#(String, Int), String)

@external(erlang, "docuconf_ffi", "write_file")
@external(javascript, "./docuconf_ffi.mjs", "write_file")
fn write_file(path: String, text: String) -> Result(Nil, String)

@external(erlang, "docuconf_ffi", "exit")
@external(javascript, "./docuconf_ffi.mjs", "exit")
fn exit(status: Int) -> a

// Values are stored by input key and read back through a typed handle made
// from the same input, so the type always matches.
@external(erlang, "docuconf_ffi", "identity")
@external(javascript, "./docuconf_ffi.mjs", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "docuconf_ffi", "identity")
@external(javascript, "./docuconf_ffi.mjs", "identity")
fn from_dynamic(value: Dynamic) -> a

@external(erlang, "docuconf_ffi", "file_exists")
@external(javascript, "./docuconf_ffi.mjs", "file_exists")
fn file_exists(path: String) -> Bool

@external(erlang, "docuconf_ffi", "now_unix")
@external(javascript, "./docuconf_ffi.mjs", "now_unix")
fn now_unix() -> Int

@external(erlang, "docuconf_ffi", "print_error")
@external(javascript, "./docuconf_ffi.mjs", "print_error")
fn print_error(message: String) -> Nil

@external(erlang, "docuconf_ffi", "pem_count")
@external(javascript, "./docuconf_ffi.mjs", "pem_count")
fn pem_count(pem: String) -> #(Int, Int)

@external(erlang, "docuconf_ffi", "keystore_verify")
@external(javascript, "./docuconf_ffi.mjs", "keystore_verify")
fn keystore_verify(
  format: String,
  content: BitArray,
  password: String,
) -> Result(Nil, String)

@external(erlang, "docuconf_ffi", "tls_check")
@external(javascript, "./docuconf_ffi.mjs", "tls_check")
fn tls_check(
  cert: String,
  key: String,
  ca: String,
  dns_names: List(String),
  key_algorithms: List(String),
  min_remaining_seconds: Int,
  now: Int,
) -> List(#(String, String))
