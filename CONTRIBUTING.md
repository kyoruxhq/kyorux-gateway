<a name="contributing-to-kong-monkey_face"></a>

# Contributing to Kyorux API Gateway

Kyorux is maintained from the source of Kong Gateway OSS 3.9.4. The upstream
license and attribution are preserved in [LICENSE](LICENSE) and [NOTICE](NOTICE).
Compatibility identifiers include the `kong` command, `kong.*` modules,
`KONG_*` settings, and the `Kong-Admin-Token` header. See the
[compatibility register](docs/compatibility.md) for supported configurations,
clients, and plugins.

## Table of contents

- [Testing Kyorux and giving feedback](#testing-kyorux-and-giving-feedback)
- [Open an issue](#open-an-issue)
- [Contributing](#contributing)
  - [Improving the documentation](#improving-the-documentation)
  - [Proposing a new plugin](#proposing-a-new-plugin)
- [Submit a pull request](#submit-a-pull-request)
  - [Git branches](#git-branches)
  - [Commit atomicity](#commit-atomicity)
  - [Commit message format](#commit-message-format)
  - [Writing changelog](#writing-changelog)
- [Build and verify a change](#build-and-verify-a-change)
  - [Static linting](#static-linting)
  - [Writing tests](#writing-tests)
- [Writing performant code](#writing-performant-code)
- [Code style](#code-style)

## Testing Kyorux and giving feedback

Use the [quick start](README.md#quick-start) to get a Kyorux instance running.
Follow the [migration guide](docs/guides/migrate-from-kong.md) to rehearse the
swap and rollback in staging with your Kong Gateway OSS configuration and
plugins.

Share what worked and what changed in a
[Migration report](https://github.com/kyoruxhq/kyorux-gateway/issues/new?template=migration-report.yml),
even if you could not complete the migration. Redact secrets and sensitive
details before sharing logs or configuration. Ask questions in
[Discussions Q&A](https://github.com/kyoruxhq/kyorux-gateway/discussions/categories/q-a).

<a name="where-to-seek-for-help"></a>
<a name="enterprise-edition"></a>
<a name="community-edition"></a>
<a name="where-to-report-bugs"></a>
<a name="where-to-submit-feature-requests"></a>

## Open an issue

- **Suspected vulnerabilities:** follow the
  [private reporting process](SECURITY.md#reporting-a-vulnerability), including
  its guidance for inherited Kong code. Keep vulnerability details out of
  ordinary issues, discussions, and pull requests.
- **Kyorux bugs and feature requests:** use the
  [Kyorux issue tracker](https://github.com/kyoruxhq/kyorux-gateway/issues).
  For bugs, include the image tag or digest, commit SHA if known, platform,
  deployment mode, steps to reproduce, expected and actual behavior, and
  relevant configuration or logs with secrets removed. For features, describe
  the use case and how to verify it.
- **Bugs reproduced in unmodified Kong Gateway:** use the
  [upstream Kong issue tracker](https://github.com/Kong/kong/issues). If the bug
  also affects Kyorux, track its impact or a backport in the Kyorux tracker.
  Share only sanitized details upstream, and keep Kyorux-specific details in
  the Kyorux tracker.

<a name="contributor-badge"></a>

## Contributing

Documentation fixes, examples, bug reproductions, design feedback, and pull
request reviews are also contributions. Write a spec under
[docs/specs/](docs/specs/) before starting a large feature.

### Improving the documentation

Update the guide or spec that owns the behavior and verify its examples against
the implementation. Use the
[documentation guide](docs/maintenance/documentation.md) to choose where
each change belongs.

### Proposing a new plugin

For a proposed plugin, describe its use case in a Kyorux issue and discuss
whether it belongs in the bundled set or a separate plugin. Review its PDK,
Lua library, and configuration requirements against the
[compatibility register](docs/compatibility.md).

<a name="submitting-a-patch"></a>

## Submit a pull request

1. Start from current `main` and use the [branch naming scheme](#git-branches).
2. Keep commits focused and follow the [commit format](#commit-message-format).
3. Use [the PR template](.github/pull_request_template.md). Link the issue,
   explain the change, list the checks you ran, and fill in the compatibility
   section for configurations, clients, and custom plugins. Update the
   [compatibility register](docs/compatibility.md) for product compatibility
   changes. For dependency changes, follow the
   [dependency review guide](docs/maintenance/dependencies.md).
4. Write code, comments, documentation, commits, and PRs in English. Use
   plain hyphens. Ask before deleting anything or force-pushing.
   Merge through a PR with CI green and maintainer approval.

Match the style of the surrounding Lua code and follow the
[code style examples](#code-style). Mark Kyorux changes in inherited Lua files
with `-- Kyorux:` and use `git cherry-pick -x` for upstream fixes.

### Git branches

If you have write access to the GitHub repository, please follow the following
naming scheme when pushing your branch(es):

- `feat/foo-bar` for new features
- `fix/foo-bar` for bug fixes
- `tests/foo-bar` when the change concerns only the test suite
- `refactor/foo-bar` when refactoring code without any behavior change
- `style/foo-bar` when addressing some style issue
- `docs/foo-bar` for updates to the README.md, this file, or similar documents
- `chore/foo-bar` when the change does not concern the functional source
- `perf/foo-bar` for performance improvements

### Commit atomicity

When submitting patches, it is important that you organize your commits in
logical units of work. You are free to propose a patch with one or many
commits, as long as their atomicity is respected. This means that no unrelated
changes should be included in a commit.

For example: you are writing a patch to fix a bug, but in your endeavour, you
spot another bug. **Do not fix both bugs in the same commit!** Finish your
work on the initial bug, propose your patch, and come back to the second bug
later on. This is also valid for unrelated style fixes, refactors, etc...

You should use your best judgment when facing such decisions. A good approach
for this is to put yourself in the shoes of the person who will review your
patch: will they understand your changes and reasoning just by reading your
commit history? Will they find unrelated changes in a particular commit? They
shouldn't!

Writing meaningful commit messages that follow our commit message format will
also help you respect this mantra (see the below section).

### Commit message format

To maintain a healthy Git history, we ask of you that you write your commit
messages as follows:

- The tense of your message must be **present**
- Your message must be prefixed by a type, and a scope
- Keep the header to 50 characters or fewer
- A blank line should be included between the header and the body
- The body of your message should not contain lines longer than 72 characters

We strive to adapt the [conventional-commits](https://www.conventionalcommits.org/en/v1.0.0/)
format.

Here is a template of what your commit message should look like:

```
<type>(<scope>): <subject>
<BLANK LINE>
<body>
<BLANK LINE>
<footer>
```

#### Type

The type of your commit indicates what type of change this commit is about. The
accepted types are:

- **feat**: A new feature
- **fix**: A bug fix
- **tests**: A change that is purely related to the test suite only (fixing
  a test, adding a test, improving its reliability, etc...)
- **docs**: Changes to the README.md, this file, or other such documents
- **style**: Changes that do not affect the meaning of the code (white-space
  trimming, formatting, etc...)
- **perf**: A code change that significantly improves performance
- **refactor**: A code change that neither fixes a bug nor adds a feature, and
  is too big to be considered just `perf`
- **chore**: Maintenance changes related to code cleaning that isn't
  considered part of a refactor, build process updates, dependency bumps, or
  auxiliary tools and libraries updates (LuaRocks, GitHub Actions, etc...).

#### Scope

The scope is the part of the codebase that is affected by your change. Choosing
it is at your discretion, but here are some of the most frequent ones:

- **proxy**: A change that affects the proxying of requests
- **router**: A change that affects the router, which matches a request to the
  desired configured API
- **admin**: A change to the Admin API
- **balancer**: Changes related to the internal Load Balancer
- **core**: Changes affecting a large part of the core, and touching many parts
  such as `proxy`, `balancer`, `dns`
- **dns**: Changes related to internal DNS resolution
- **dao**: A change related to the DAO, the interface to the datastores
- **cli**: Changes to the CLI
- **cache**: Changes to the configuration entities caching (datastore entities)
- **deps**: When updating dependencies (to be used with the `chore` prefix)
- **conf**: Configuration-related changes (new values, improvements...)
- **`<plugin-name>`**: This could be `basic-auth`, or `ldap` for example
- `*`: When the change affects too many parts of the codebase at once (this
  should be rare and avoided)

#### Subject

Your subject should contain a succinct description of the change. It should be
written so that:

- It uses the present, imperative tense: "fix typo", and not "fixed" or "fixes"
- It is **not** capitalized: "fix typo", and not "Fix typo"
- It does **not** include a period. :smile:

#### Body

The body of your commit message should contain a detailed description of your
changes. Ideally, if the change is significant, you should explain its
motivation and the chosen implementation, and justify it.

As previously mentioned, lines in the commit messages should not exceed 72
characters.

#### Footer

The footer is the ideal place to link to related material about the change:
related GitHub issues, Pull Requests, fixed bug reports, etc...

#### Examples

Here are a few examples of good commit messages to take inspiration from:

```
fix(admin): send HTTP 405 on unsupported method

The appropriate status code when the request method is not supported
on an endpoint is 405. We previously used to send HTTP 404, which
is not appropriate. This updates the Admin API helpers to properly
return 405 on such user errors.

* return 405 when the method is not supported in the Admin API helpers
* add a new test case in the Admin API test suite

Refs #<issue-number>
```

Or:

```
tests(proxy): add a new test case for URI encoding

When proxying upstream, the URI sent by Kyorux should be the one
received from the client, even if it was percent-encoded.

This adds a new test case which was missing, to ensure it is
the case.
```

<a name="adding-changelog"></a>

### Writing changelog

Record user-visible changes under `Unreleased` in
[CHANGELOG-KYORUX.md](CHANGELOG-KYORUX.md). [CHANGELOG.md](CHANGELOG.md)
and [CHANGELOG-OLD.md](CHANGELOG-OLD.md) preserve upstream history.

## Build and verify a change

Follow the [development guide](kyorux/dev/README.md) to set up the Docker
builder and test services. Run commands from the repository root and run one
suite at a time. Use the [CI input filters](kyorux/dev/README.md#ci-input-filters)
to see which checks apply to your change.

### Static linting

Follow the [lint setup](kyorux/dev/README.md#lint) and run `make lint` for
Lua changes. It also checks for focused test markers.

### Writing tests

We use [busted](https://lunarmodules.github.io/busted/) to write our tests.
Add or update tests in the suite that covers your change and run them using the
[local spec setup](kyorux/dev/README.md#3-kongs-test-suite-kong-ci-like-services).

- `spec/01-unit` gathers our unit tests (to test a given Lua module or
  function)
- `spec/02-integration` contains tests that start the gateway (with a
  database when required), exercise its Admin API and proxy, and check the
  responses
- `spec/03-plugins` contains tests (both unit and integration) for the bundled
  plugins

A few guidelines when writing tests:

- Make sure to use appropriate `describe` and `it` blocks, so it's obvious what is being
  tested exactly
- Ensure the atomicity of your tests: no test should be asserting two
  unrelated behaviors at the same time
- Run datastore-related tests against PostgreSQL with the documented services

And a few recommendations, when asserting types:

```lua
-- bad
assert.Nil(foo)
assert.True(bar)

-- good
assert.is_nil(foo)
assert.is_true(bar)
```

Comparing tables:

```lua
-- bad (most of the time)
assert.equal(t1, t2)

-- good
assert.same(t1, t2)
```

## Writing performant code

The gateway runs on LuaJIT. Follow these practices for request-path code.

- Do **not** instantiate global variables
- Consult the [LuaJIT wiki](http://wiki.luajit.org/Home)
- Follow the [Performance
  Guide](https://www.freelists.org/post/luajit/Tuning-numerical-computations-for-LuaJIT-was-Re-ANN-Sci10beta1)
  recommendations
- Do **not** use [NYI functions](http://wiki.luajit.org/NYI) on hot code paths
- Prefer using the FFI over traditional bindings via the Lua C API
- Avoid table rehash by pre-allocating the slots of your tables when possible

  ```lua
  -- bad
  local t = {}
  for i = 1, 100 do
    t[i] = i
  end

  -- good
  local new_tab = require "table.new"
  local t = new_tab(100, 0)
  for i = 1, 100 do
    t[i] = i
  end
  ```

- Cache the globals used by your hot code paths,
  the cached name should be the original name replaced `.` by `_`

  ```lua
  -- bad
  for i = 1, 100 do
    t[i] = math.random()
  end

  -- good
  local math_random = math.random
  for i = 1, 100 do
    t[i] = math_random()
  end
  ```

  For OpenResty built-in APIs, we may drop `ngx.` in the localized version

  ```lua
  local req_get_post_args = ngx.req.get_post_args
  ```

  Non-hot paths are localization-optional

  ```lua
  if err then
    ngx.log(ngx.ERR, ...) -- this is fine as the error condition is not on the hot path
  end
  ```

- Cache the length and indices of your tables to avoid unnecessary CPU cycles

  ```lua
  -- bad
  for i = 1, 100 do
    t[#t + 1] = other_tab[#other_tab]
  end

  -- good
  local n = 0
  local n_other_tab = #other_tab
  for i = 1, 100 do
    n = n + 1
    t[n] = other_tab[n_other_tab]
  end
  ```

And finally, most importantly: use your best judgment to design an
efficient algorithm. Doing so will always be more performant than a
poorly designed algorithm, even following all the performance tricks of the
language you are using. :smile:

## Code style

In order to ensure a healthy and consistent codebase, we ask of you that you
respect the adopted code style. This section contains a non-exhaustive list
of preferred styles for writing Lua. It is opinionated, but follows the
code styles of OpenResty and, by association, Nginx. OpenResty or Nginx
contributors should find themselves at ease when contributing to Kyorux.

- No line should be longer than 80 characters
- Indentation should consist of 2 spaces

When you are unsure about the style to adopt, please browse other parts of the
codebase to find a similar case, and stay consistent with it.

You might also notice places in the codebase where the described style is not
respected. This is due to legacy code. **Contributions to update the code to
the recommended style are welcome!**

[Back to TOC](#table-of-contents)

### Table of Contents - Code style

- [Modules](#modules)
- [Variables](#variables)
- [Tables](#tables)
- [Strings](#strings)
- [Functions](#functions)
- [Conditional expressions](#conditional-expressions)

[Back to TOC](#table-of-contents)

### Modules

When writing a module (a Lua file), separate logical blocks of code with
**two** blank lines:

```lua
local foo = require "kong.foo"


local _M = {}


function _M.bar()
  -- do thing...
end


function _M.baz()
  -- do thing...
end


return _M
```

[Back to code style TOC](#table-of-contents---code-style)

[Back to TOC](#table-of-contents)

### Variables

When naming a variable or function, **do** use snake_case:

```lua
-- bad
local myString = "hello world"

-- good
local my_string = "hello world"
```

When assigning a constant variable, **do** give it an uppercase name:

```lua
-- bad
local max_len = 100

-- good
local MAX_LEN = 100
```

[Back to code style TOC](#table-of-contents---code-style)

[Back to TOC](#table-of-contents)

### Tables

Use the constructor syntax, and **do** include a trailing comma:

```lua
-- bad
local t = {}
t.foo = "hello"
t.bar = "world"

-- good
local t = {
  foo = "hello",
  bar = "world", -- note the trailing comma
}
```

On single-line constructors, **do** include spaces around curly-braces and
assignments:

```lua
-- bad
local t = {foo="hello",bar="world"}

-- good
local t = { foo = "hello", bar = "world" }
```

Prefer `ipairs()` to `for` loop when iterating an array,
which gives us more readability:

```lua
-- bad
for i = 1, #t do
  ...
end

-- good
for _, v in ipairs(t) do
  ...
end
```

[Back to code style TOC](#table-of-contents---code-style)

[Back to TOC](#table-of-contents)

### Strings

**Do** favor the use of double quotes in all Lua code (plain files and
`*_by_lua_block` directives):

```lua
-- bad
local str = 'hello'

-- good
local str = "hello"
```

If a string contains double quotes, **do** favor long bracket strings:

```lua
-- bad
local str = "message: \"hello\""

-- good
local str = [[message: "hello"]]
```

When using the concatenation operator, **do** insert spaces around it:

```lua
-- bad
local str = "hello ".."world"

-- good
local str = "hello " .. "world"
```

If a string is too long, **do** break it into multiple lines,
and join them with the concatenation operator:

```lua
-- bad
local str = "It is a very very very long string, that should be broken into multiple lines."

-- good
local str = "It is a very very very long string, " ..
            "that should be broken into multiple lines."
```

[Back to code style TOC](#table-of-contents---code-style)

[Back to TOC](#table-of-contents)

### Functions

Prefer the function syntax over variable syntax:

```lua
-- bad
local foo = function()

end

-- good
local function foo()

end
```

Perform validation early and return as early as possible:

```lua
-- bad
local function check_name(name)
  local valid = #name > 3
  valid = valid and #name < 30

  -- other validations

  return valid
end

-- good
local function check_name(name)
  if #name <= 3 or #name >= 30 then
    return false
  end

  -- other validations

  return true
end
```

Follow the return values conventions: Lua supports multiple return values, and
by convention, handles recoverable errors by returning `nil` plus a `string`
describing the error:

```lua
-- bad
local function check()
  local ok, err = do_thing()
  if not ok then
    return false, { message = err }
  end

  return true
end

-- good
local function check()
  local ok, err = do_thing()
  if not ok then
    return nil, "could not do thing: " .. err
  end

  return true
end
```

When a function call makes a line go over 80 characters, **do** align the
overflowing arguments to the first one:

```lua
-- bad
local str = string.format("SELECT * FROM users WHERE first_name = '%s'", first_name)

-- good
local str = string.format("SELECT * FROM users WHERE first_name = '%s'",
                          first_name)
```

[Back to code style TOC](#table-of-contents---code-style)

[Back to TOC](#table-of-contents)

### Conditional expressions

Avoid writing 1-line conditions, **do** indent the child branch:

```lua
-- bad
if err then return nil, err end

-- good
if err then
  return nil, err
end
```

When testing the assignment of a value, **do** use shortcuts, unless you
care about the difference between `nil` and `false`:

```lua
-- bad
if str ~= nil then

end

-- good
if str then

end
```

When creating multiple branches that span multiple lines, **do** include a
blank line above the `elseif` and `else` statements:

```lua
-- bad
if foo then
  do_stuff()
  keep_doing_stuff()
elseif bar then
  do_other_stuff()
  keep_doing_other_stuff()
else
  error()
end

-- good
if thing then
  do_stuff()
  keep_doing_stuff()

elseif bar then
  do_other_stuff()
  keep_doing_other_stuff()

else
  error()
end
```

For one-line blocks, blank lines are not necessary:

```lua
--- good
if foo then
  do_stuff()
else
  error("failed!")
end
```

Note in the correct "long" example that if some branches are long, then all
branches are created with the preceding blank line (including the one-liner
`else` case).

When a branch returns, **do not** create subsequent branches, but write the
rest of your logic on the parent branch:

```lua
-- bad
if not str then
  return nil, "bad value"
else
  do_thing(str)
end

-- good
if not str then
  return nil, "bad value"
end

do_thing(str)
```

When assigning a value or returning from a function, **do** use ternaries if
it makes the code more readable:

```lua
-- bad
local foo
if bar then
  foo = "hello"

else
  foo = "world"
end

-- good
local foo = bar and "hello" or "world"
```

When an expression makes a line longer than 80 characters, **do** align the
expression on the following lines:

```lua
-- bad
if thing_one < 1 and long_and_complicated_function(arg1, arg2) < 10 or thing_two > 10 then

end

-- good
if thing_one < 1 and long_and_complicated_function(arg1, arg2) < 10
   or thing_two > 10
then

end
```

When invoking `ngx.log()` with some variable as input, prefer vararg-style
calls rather than using the string concatenation operator (`..`):

```lua
-- bad
ngx.log(ngx.DEBUG, "if `my_var` is nil, this code throws an exception: " .. my_var)

-- good
ngx.log(ngx.DEBUG, "if `my_var` is nil, this code is fine: ", my_var)
```

[Back to code style TOC](#table-of-contents---code-style)

[Back to TOC](#table-of-contents)
