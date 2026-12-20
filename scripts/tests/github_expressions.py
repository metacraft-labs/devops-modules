"""A local evaluator for the GitHub Actions expression language.

GitHub evaluates `${{ }}` on its hosted service, so a workflow's `if:` and
`env:` expressions cannot be run locally. This evaluator implements the subset
those tests need, following the documented semantics rather than Python's:

* `&&` and `||` return an OPERAND, not a Boolean, and short-circuit, so
  `x != '' && fromJSON(x) || ''` never decodes an empty string.
* `==`, `!=` and `contains()` compare strings case-insensitively, and
  operands of different types are coerced to numbers.
* `contains(array, item)` matches an element; `contains(string, sub)` matches
  a substring.
* Truthiness: false, 0, '', null and NaN are falsy.
* A missing property is null.

https://docs.github.com/en/actions/reference/workflows-and-actions/expressions

Status functions read `cancelled` and `needs.*.result` from the context. The
implicit `success() &&` that GitHub prepends to a job or step `if:` without a
status function is applied by `condition()`, not by `evaluate()`.
"""

import functools
import json
import math
import re

_TOKEN = re.compile(
    r"\s*(?:"
    r"(?P<num>-?(?:0x[0-9a-fA-F]+|\d+(?:\.\d+)?(?:[eE][+-]?\d+)?))"
    r"|(?P<str>'(?:[^']|'')*')"
    r"|(?P<op>==|!=|<=|>=|&&|\|\||[!<>().,\[\]*])"
    r"|(?P<ident>[A-Za-z_][A-Za-z0-9_-]*)"
    r")"
)

STATUS_FUNCTIONS = ("success", "failure", "cancelled", "always")


class ExpressionError(Exception):
    pass


def strip(value):
    value = value.strip()
    if value.startswith("${{") and value.endswith("}}"):
        return value[3:-2].strip()
    return value


def _tokens(text):
    out, pos = [], 0
    text = text.rstrip()
    while pos < len(text):
        m = _TOKEN.match(text, pos)
        if not m or m.end() == pos:
            raise ExpressionError(f"cannot tokenize at {text[pos:pos + 20]!r}")
        kind = m.lastgroup
        out.append((kind, m.group(kind)))
        pos = m.end()
    return out


@functools.lru_cache(maxsize=None)
def _tokens_cached(text):
    return tuple(_tokens(text))


def _upper(value):
    return value.upper()


def to_string(value):
    if value is None:
        return ""
    if value is True:
        return "true"
    if value is False:
        return "false"
    if isinstance(value, float):
        if math.isnan(value):
            return "NaN"
        return str(int(value)) if value == int(value) else repr(value)
    if isinstance(value, (list, dict)):
        return "Array" if isinstance(value, list) else "Object"
    return value


def to_number(value):
    if value is None:
        return 0.0
    if isinstance(value, bool):
        return 1.0 if value else 0.0
    if isinstance(value, (int, float)):
        return float(value)
    if isinstance(value, str):
        text = value.strip()
        if text == "":
            return 0.0
        try:
            return float(int(text, 16)) if text.lower().startswith("0x") else float(text)
        except ValueError:
            return math.nan
    return math.nan


def truthy(value):
    if value is None or value is False:
        return False
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        return not (value == 0 or math.isnan(value))
    if isinstance(value, str):
        return value != ""
    return True


def _equal(left, right):
    if isinstance(left, (list, dict)) or isinstance(right, (list, dict)):
        return left is right
    if type(left) is type(right):
        if isinstance(left, str):
            return _upper(left) == _upper(right)
        return left == right
    return to_number(left) == to_number(right)


def _contains(search, item):
    if isinstance(search, list):
        return any(_equal(element, item) for element in search)
    return _upper(to_string(item)) in _upper(to_string(search))


def _to_json(value):
    # GitHub serialises with two-space indentation and does not escape
    # non-ASCII characters.
    return json.dumps(value, indent=2, ensure_ascii=False)


def _from_json(value):
    try:
        return json.loads(to_string(value))
    except ValueError as error:
        raise ExpressionError(f"fromJSON: {error}") from None


def _format(template, *args):
    out, i = [], 0
    template = to_string(template)
    while i < len(template):
        ch = template[i]
        if template.startswith("{{", i):
            out.append("{"); i += 2
        elif template.startswith("}}", i):
            out.append("}"); i += 2
        elif ch == "{":
            end = template.index("}", i)
            out.append(to_string(args[int(template[i + 1:end])])); i = end + 1
        else:
            out.append(ch); i += 1
    return "".join(out)


class _Parser:
    """Compiles an expression into a function of the context, once."""

    def __init__(self, text):
        self.tokens = _tokens(text)
        self.i = 0

    def peek(self):
        return self.tokens[self.i] if self.i < len(self.tokens) else (None, None)

    def take(self, op=None):
        token = self.peek()
        if op is not None and token != ("op", op):
            raise ExpressionError(f"expected {op!r}, found {token[1]!r}")
        self.i += 1
        return token

    def compile(self):
        code = self.parse_or()
        if self.i != len(self.tokens):
            raise ExpressionError(f"trailing tokens at {self.peek()[1]!r}")
        return code

    # `&&` and `||` evaluate their right operand only when they need it.
    def parse_or(self):
        left = self.parse_and()
        while self.peek() == ("op", "||"):
            self.take()
            right = self.parse_and()
            left = (lambda l, r: lambda c: (lambda v: v if truthy(v) else r(c))(l(c)))(left, right)
        return left

    def parse_and(self):
        left = self.parse_compare()
        while self.peek() == ("op", "&&"):
            self.take()
            right = self.parse_compare()
            left = (lambda l, r: lambda c: (lambda v: r(c) if truthy(v) else v)(l(c)))(left, right)
        return left

    def parse_compare(self):
        left = self.parse_unary()
        while self.peek()[0] == "op" and self.peek()[1] in ("==", "!=", "<", "<=", ">", ">="):
            op = self.take()[1]
            right = self.parse_unary()

            def compare(c, l=left, r=right, op=op):
                a, b = l(c), r(c)
                if op == "==":
                    return _equal(a, b)
                if op == "!=":
                    return not _equal(a, b)
                if isinstance(a, str) and isinstance(b, str):
                    a, b = _upper(a), _upper(b)
                else:
                    a, b = to_number(a), to_number(b)
                return {"<": a < b, "<=": a <= b, ">": a > b, ">=": a >= b}[op]

            left = compare
        return left

    def parse_unary(self):
        if self.peek() == ("op", "!"):
            self.take()
            operand = self.parse_unary()
            return lambda c: not truthy(operand(c))
        return self.parse_postfix()

    def parse_postfix(self):
        value = self.parse_primary()
        while True:
            token = self.peek()
            if token == ("op", "."):
                self.take()
                kind, name = self.take()
                if (kind, name) == ("op", "*"):
                    value = (lambda v: lambda c: _star(v(c)))(value)
                elif kind == "ident":
                    value = (lambda v, n: lambda c: _property(v(c), n))(value, name)
                else:
                    raise ExpressionError(f"bad property {name!r}")
            elif token == ("op", "["):
                self.take()
                index = self.parse_or()
                self.take("]")
                value = (lambda v, ix: lambda c: _index(v(c), ix(c)))(value, index)
            else:
                return value

    def parse_primary(self):
        kind, text = self.take()
        if kind == "num":
            number = float(int(text, 16)) if text.lower().startswith(("0x", "-0x")) else float(text)
            return lambda c: number
        if kind == "str":
            literal = text[1:-1].replace("''", "'")
            return lambda c: literal
        if (kind, text) == ("op", "("):
            inner = self.parse_or()
            self.take(")")
            return inner
        if kind == "ident":
            lowered = text.lower()
            if lowered in ("true", "false"):
                value = lowered == "true"
                return lambda c: value
            if lowered == "null":
                return lambda c: None
            if self.peek() == ("op", "("):
                self.take()
                args = []
                if self.peek() != ("op", ")"):
                    args.append(self.parse_or())
                    while self.peek() == ("op", ","):
                        self.take()
                        args.append(self.parse_or())
                self.take(")")
                return _function(lowered, args)
            return lambda c: _property(c, text)
        raise ExpressionError(f"unexpected {text!r}")


def _function(name, args):
    def results(c):
        return c.get("needs.*.result", [])

    fns = {
        "contains": lambda c: _contains(args[0](c), args[1](c)),
        "startswith": lambda c: _upper(to_string(args[0](c))).startswith(_upper(to_string(args[1](c)))),
        "endswith": lambda c: _upper(to_string(args[0](c))).endswith(_upper(to_string(args[1](c)))),
        "tojson": lambda c: _to_json(args[0](c)),
        "fromjson": lambda c: _from_json(args[0](c)),
        "format": lambda c: _format(*[a(c) for a in args]),
        "always": lambda c: True,
        "cancelled": lambda c: bool(c.get("cancelled", False)),
        "success": lambda c: not c.get("cancelled", False) and all(r == "success" for r in results(c)),
        "failure": lambda c: "failure" in results(c),
    }
    if name not in fns:
        raise ExpressionError(f"unsupported function {name}()")
    return fns[name]


def _property(value, name):
    if isinstance(value, dict):
        for key in value:
            if isinstance(key, str) and key.lower() == name.lower():
                return value[key]
    return None


def _index(value, index):
    if isinstance(value, list):
        number = to_number(index)
        if math.isnan(number) or int(number) != number or not 0 <= number < len(value):
            return None
        return value[int(number)]
    return _property(value, to_string(index))


def _star(value):
    if isinstance(value, dict):
        return list(value.values())
    if isinstance(value, list):
        return list(value)
    return []


@functools.lru_cache(maxsize=None)
def _compiled(text):
    return _Parser(text).compile()


def evaluate(text, context):
    """Evaluate one expression (with or without `${{ }}`) and return its value."""
    return _compiled(strip(text))(context)


def interpolate(text, context):
    """Render a string value that may embed `${{ }}` (an `env:` or `with:` value)."""
    if not isinstance(text, str):
        return text
    return re.sub(r"\$\{\{(.*?)\}\}", lambda m: to_string(evaluate(m.group(1), context)), text,
                  flags=re.S)


def condition(text, context):
    """Whether a job or step with this `if:` runs. None/absent means success()."""
    if text is None:
        text = "success()"
    if isinstance(text, bool):
        text = "true" if text else "false"
    body = strip(str(text))
    names = {value.lower() for kind, value in _tokens_cached(body) if kind == "ident"}
    if not names & set(STATUS_FUNCTIONS):
        body = f"success() && ({body})"
    return truthy(evaluate(body, context))
