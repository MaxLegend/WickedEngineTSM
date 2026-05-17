---
name: cpp-core-guidelines-standards
description: Comprehensive modern C++ coding standards based on the C++ Core Guidelines for C++17/20/23. Use when writing, reviewing, refactoring, or architecting modern C++ code with emphasis on RAII, type safety, immutability, concurrency safety, and clean interfaces.
---

# C++ Coding Standards (C++ Core Guidelines)

Comprehensive coding standards for modern C++ (C++17/20/23) derived from the C++ Core Guidelines.

Focus areas:

- Type safety
- Resource safety
- RAII
- Immutability
- Concurrency correctness
- Clarity and maintainability
- Modern language features
- Architectural consistency

---

# When to Use

Use this skill when:

- Writing new C++ code
- Reviewing or refactoring existing code
- Designing APIs and class hierarchies
- Choosing between language features
- Enforcing consistent coding standards
- Building performance-sensitive systems
- Writing concurrent or parallel code
- Implementing generic/template-based abstractions

---

# When NOT to Use

Do not use this skill for:

- Non-C++ projects
- Pure C codebases without modern C++ support
- Bare-metal systems where constraints require deviations
- Legacy environments that prohibit C++17/20/23 features

---

# Cross-Cutting Principles

## RAII Everywhere

Bind resource lifetime to object lifetime.

Guidelines:
- P.8
- R.1
- E.6
- CP.20

## Immutability by Default

Prefer:

- const
- constexpr
- immutable state

Guidelines:
- P.10
- Con.1-5
- ES.25

## Type Safety

Use the type system to prevent errors at compile time.

Guidelines:
- P.4
- I.4
- ES.46-49
- Enum.3

## Express Intent

Names, types, concepts, and interfaces should communicate meaning clearly.

Guidelines:
- P.3
- F.1
- NL.1-2
- T.10

## Minimize Complexity

Simple code is safer and easier to maintain.

Guidelines:
- F.2
- F.3
- ES.5
- Per.4
- Per.5

## Prefer Value Semantics

Prefer:

- scoped objects
- return-by-value
- ownership clarity

instead of pervasive pointer semantics.

---

# Philosophy & Interfaces (P.*, I.*)

## Key Rules

| Rule | Summary |
|---|---|
| P.1 | Express ideas directly in code |
| P.3 | Express intent |
| P.4 | Prefer static type safety |
| P.5 | Prefer compile-time checking |
| P.8 | Never leak resources |
| P.10 | Prefer immutable data |
| I.1 | Make interfaces explicit |
| I.2 | Avoid non-const globals |
| I.4 | Use strong typing |
| I.11 | Never transfer ownership via raw pointers |
| I.23 | Keep function argument count low |

---

## Good Example

```cpp
struct Temperature {
    double kelvin;
};

Temperature boil(const Temperature& water);
```

## Bad Example

```cpp
double boil(double* temp);

int g_counter = 0;
```

---

# Functions (F.*)

## Core Rules

| Rule | Summary |
|---|---|
| F.1 | Use carefully named functions |
| F.2 | One logical operation per function |
| F.3 | Keep functions short |
| F.4 | Use constexpr where possible |
| F.6 | Use noexcept when appropriate |
| F.8 | Prefer pure functions |
| F.16 | Parameter passing rules |
| F.20 | Prefer return values |
| F.21 | Return structs for multiple outputs |
| F.43 | Never return local references |

---

# Parameter Passing

```cpp
void print(int x);

void analyze(const std::string& data);

void transform(std::string s);
```

---

# Returning Values

```cpp
struct ParseResult {
    std::string token;
    int position;
};

ParseResult parse(std::string_view input);
```

Avoid output parameters:

```cpp
void parse(std::string_view input,
           std::string& token,
           int& pos);
```

---

# constexpr and Pure Functions

```cpp
constexpr int factorial(int n) noexcept {
    return (n <= 1)
        ? 1
        : n * factorial(n - 1);
}

static_assert(factorial(5) == 120);
```

---

# Function Anti-Patterns

Avoid:

- Returning `T&&`
- `va_arg`
- C-style variadics
- Capturing references across threads
- Returning `const T`
- Long multi-purpose functions

---

# Classes & Class Hierarchies (C.*)

## Core Rules

| Rule | Summary |
|---|---|
| C.2 | Use class for invariants |
| C.9 | Minimize member exposure |
| C.20 | Prefer Rule of Zero |
| C.21 | Apply Rule of Five correctly |
| C.35 | Correct virtual destructor usage |
| C.41 | Fully initialize objects |
| C.46 | Use explicit constructors |
| C.67 | Suppress copying for polymorphic types |
| C.128 | Use exactly one of virtual/override/final |

---

# Rule of Zero

```cpp
struct Employee {
    std::string name;
    std::string department;
    int id;
};
```

---

# Rule of Five

```cpp
class Buffer {
public:
    explicit Buffer(std::size_t size)
        : data_(std::make_unique<char[]>(size)),
          size_(size) {}

    ~Buffer() = default;

    Buffer(const Buffer& other);
    Buffer& operator=(const Buffer& other);

    Buffer(Buffer&&) noexcept = default;
    Buffer& operator=(Buffer&&) noexcept = default;

private:
    std::unique_ptr<char[]> data_;
    std::size_t size_;
};
```

---

# Virtual Interfaces

```cpp
class Shape {
public:
    virtual ~Shape() = default;
    virtual double area() const = 0;
};

class Circle : public Shape {
public:
    explicit Circle(double r)
        : radius_(r) {}

    double area() const override {
        return 3.14159 * radius_ * radius_;
    }

private:
    double radius_;
};
```

---

# Class Anti-Patterns

Avoid:

- Virtual calls inside constructors/destructors
- memcpy/memset on non-trivial types
- Multiple default arguments across overrides
- Public mutable data
- Raw owning pointers

---

# Resource Management (R.*)

## Core Rules

| Rule | Summary |
|---|---|
| R.1 | Use RAII |
| R.3 | Raw pointers are non-owning |
| R.5 | Prefer scoped objects |
| R.10 | Avoid malloc/free |
| R.11 | Avoid explicit new/delete |
| R.20 | Use smart pointers |
| R.21 | Prefer unique_ptr |
| R.22 | Use make_shared |

---

# Smart Pointer Usage

```cpp
auto widget = std::make_unique<Widget>("config");

auto cache = std::make_shared<Cache>(1024);
```

Raw pointers are observers:

```cpp
void render(const Widget* w);
```

---

# RAII Pattern

```cpp
class FileHandle {
public:
    explicit FileHandle(const std::string& path);

    ~FileHandle();

    FileHandle(const FileHandle&) = delete;
    FileHandle& operator=(const FileHandle&) = delete;

private:
    std::FILE* handle_;
};
```

---

# Resource Anti-Patterns

Avoid:

- Naked new/delete
- malloc/free
- Manual ownership tracking
- shared_ptr overuse
- Multiple allocations in one expression

---

# Expressions & Statements (ES.*)

## Core Rules

| Rule | Summary |
|---|---|
| ES.5 | Keep scopes small |
| ES.20 | Always initialize |
| ES.23 | Prefer {} initialization |
| ES.25 | Prefer const |
| ES.28 | Use lambdas for complex initialization |
| ES.45 | Avoid magic constants |
| ES.46 | Avoid narrowing conversions |
| ES.47 | Use nullptr |
| ES.48 | Avoid casts |
| ES.50 | Never cast away const |

---

# Initialization

```cpp
const int max_retries{3};

const std::vector<int> primes{
    2, 3, 5, 7, 11
};
```

---

# Complex Const Initialization

```cpp
const auto config = [&] {
    Config c;
    c.timeout = std::chrono::seconds{30};
    return c;
}();
```

---

# Expression Anti-Patterns

Avoid:

- Uninitialized variables
- NULL and 0 for pointers
- C-style casts
- Magic numbers
- Signed/unsigned mixing
- Deep nesting
- Reused variable names

---

# Error Handling (E.*)

## Core Rules

| Rule | Summary |
|---|---|
| E.1 | Define error strategy early |
| E.2 | Use exceptions for failures |
| E.6 | Use RAII |
| E.12 | Use noexcept appropriately |
| E.14 | Use custom exception types |
| E.15 | Throw by value, catch by reference |
| E.16 | Destructors must not fail |
| E.17 | Don't over-catch exceptions |

---

# Exception Hierarchy

```cpp
class AppError : public std::runtime_error {
public:
    using std::runtime_error::runtime_error;
};

class NetworkError : public AppError {
public:
    NetworkError(const std::string& msg, int code)
        : AppError(msg),
          status_code(code) {}

    int status_code;
};
```

---

# Error Handling Anti-Patterns

Avoid:

- Throwing primitive types
- Catching by value
- Empty catch blocks
- Exceptions for control flow
- errno-style global state

---

# Constants & Immutability (Con.*)

## Core Rules

| Rule | Summary |
|---|---|
| Con.1 | Immutable by default |
| Con.2 | Member functions const by default |
| Con.3 | Pass const references |
| Con.4 | Use const after construction |
| Con.5 | Use constexpr for compile-time values |

---

# Immutable Design

```cpp
class Sensor {
public:
    explicit Sensor(std::string id)
        : id_(std::move(id)) {}

    const std::string& id() const {
        return id_;
    }

private:
    const std::string id_;
};
```

---

# Compile-Time Constants

```cpp
constexpr double PI = 3.14159265358979;

constexpr int MAX_SENSORS = 256;
```

---

# Concurrency & Parallelism (CP.*)

## Core Rules

| Rule | Summary |
|---|---|
| CP.2 | Avoid data races |
| CP.3 | Minimize shared mutable state |
| CP.4 | Think in tasks |
| CP.8 | Don't use volatile for sync |
| CP.20 | Use RAII locks |
| CP.21 | Use scoped_lock |
| CP.22 | Don't call unknown code under lock |
| CP.42 | Wait with conditions |
| CP.44 | Name lock guards |
| CP.100 | Avoid lock-free unless necessary |

---

# Safe Locking

```cpp
class ThreadSafeQueue {
public:
    void push(int value) {
        std::lock_guard<std::mutex> lock(mutex_);
        queue_.push(value);
    }

private:
    std::mutex mutex_;
};
```

---

# Multiple Mutexes

```cpp
std::scoped_lock lock(from.mutex_, to.mutex_);
```

---

# Concurrency Anti-Patterns

Avoid:

- volatile for synchronization
- Detached threads
- Unnamed lock guards
- Calling callbacks under locks
- DIY lock-free algorithms

---

# Templates & Generic Programming (T.*)

## Core Rules

| Rule | Summary |
|---|---|
| T.1 | Use templates for abstraction |
| T.2 | Generic algorithms |
| T.10 | Use concepts |
| T.11 | Prefer standard concepts |
| T.13 | Prefer shorthand concepts |
| T.43 | Prefer using over typedef |
| T.120 | Avoid excessive TMP |
| T.144 | Overload instead of specializing function templates |

---

# Concepts (C++20)

```cpp
template<std::integral T>
T gcd(T a, T b);
```

---

# Range-Based Constraints

```cpp
void sort(std::ranges::random_access_range auto& range);
```

---

# Custom Concepts

```cpp
template<typename T>
concept Serializable = requires(const T& t) {
    { t.serialize() }
        -> std::convertible_to<std::string>;
};
```

---

# Template Anti-Patterns

Avoid:

- Unconstrained templates
- Function template specialization
- Heavy TMP where constexpr works
- typedef in modern code

---

# Standard Library (SL.*)

## Core Rules

| Rule | Summary |
|---|---|
| SL.1 | Prefer libraries |
| SL.2 | Prefer STL |
| SL.con.1 | Prefer vector/array |
| SL.con.2 | Prefer vector |
| SL.str.1 | Use std::string |
| SL.str.2 | Use std::string_view |
| SL.io.50 | Avoid std::endl |

---

# Containers

```cpp
std::array<int, 4> fixed_data{
    1, 2, 3, 4
};

std::vector<std::string> dynamic_data;
```

---

# String Ownership

```cpp
std::string build_greeting(std::string_view name);
```

---

# Output Streams

```cpp
std::cout << "result: " << value << '\n';
```

---

# Enumerations (Enum.*)

## Core Rules

| Rule | Summary |
|---|---|
| Enum.1 | Prefer enums over macros |
| Enum.3 | Prefer enum class |
| Enum.5 | Avoid ALL_CAPS |
| Enum.6 | Avoid unnamed enums |

---

# Scoped Enums

```cpp
enum class Color {
    red,
    green,
    blue
};
```

---

# Enumeration Anti-Patterns

Avoid:

- Plain enums
- ALL_CAPS enumerators
- Macro constants
- Anonymous enums

---

# Source Files & Naming (SF.*, NL.*)

## Core Rules

| Rule | Summary |
|---|---|
| SF.1 | Use .cpp and .h |
| SF.7 | No using namespace in headers |
| SF.8 | Use include guards |
| SF.11 | Headers must be self-contained |
| NL.5 | Avoid Hungarian notation |
| NL.8 | Consistent naming |
| NL.9 | ALL_CAPS only for macros |
| NL.10 | Prefer underscore_style |

---

# Include Guards

```cpp
#ifndef PROJECT_MODULE_WIDGET_H
#define PROJECT_MODULE_WIDGET_H

class Widget {};

#endif
```

---

# Naming Conventions

```cpp
namespace my_project {

constexpr int max_buffer_size = 4096;

class tcp_connection {
private:
    std::string host_;
};

}
```

---

# Naming Anti-Patterns

Avoid:

- using namespace std in headers
- Inclusion-order dependencies
- Hungarian notation
- ALL_CAPS variables/constants

---

# Performance (Per.*)

## Core Rules

| Rule | Summary |
|---|---|
| Per.1 | Don't optimize blindly |
| Per.2 | Avoid premature optimization |
| Per.6 | Measure performance |
| Per.7 | Enable optimization by design |
| Per.10 | Trust the type system |
| Per.11 | Prefer compile-time computation |
| Per.19 | Access memory predictably |

---

# Compile-Time Computation

```cpp
constexpr auto lookup_table = [] {
    std::array<int, 256> table{};
    return table;
}();
```

---

# Cache-Friendly Layout

```cpp
std::vector<Point> points;

std::vector<std::unique_ptr<Point>> indirect_points;
```

---

# Performance Anti-Patterns

Avoid:

- Optimizing without profiling
- Clever low-level hacks
- Ignoring cache locality
- Overusing dynamic allocation

---

# Quick Reference Checklist

Before marking work complete:

- No raw new/delete
- RAII used consistently
- Objects initialized immediately
- const/constexpr by default
- enum class instead of enum
- nullptr instead of NULL
- No narrowing conversions
- No C-style casts
- explicit constructors
- Rule of Zero or Rule of Five
- Correct virtual destructors
- Concepts used for templates
- No using namespace in headers
- Include guards everywhere
- RAII locks for synchronization
- Exceptions thrown by value and caught by reference
- '\n' instead of std::endl
- No magic numbers
