---
name: memory-safety-patterns
description: Cross-language memory safety patterns including RAII, ownership, smart pointers, bounds checking, and resource management. Use when writing systems code, debugging memory issues, preventing use-after-free, implementing safe concurrency, or choosing memory-safe architecture patterns.
---

# Memory Safety Patterns

Cross-language patterns for memory-safe programming including:

- RAII
- ownership
- smart pointers
- bounds checking
- resource management
- data race prevention

---

# When to Use This Skill

Use this skill when:

- Writing memory-safe systems code
- Managing resources (files, sockets, memory)
- Preventing use-after-free and memory leaks
- Implementing RAII patterns
- Choosing languages for safety-critical systems
- Debugging memory corruption issues
- Preventing data races and concurrency bugs
- Working with ownership models

---

# Core Concepts

## 1. Memory Bug Categories

| Bug Type | Description | Prevention |
|---|---|---|
| Use-after-free | Access freed memory | Ownership, RAII |
| Double-free | Free same memory twice | Smart pointers |
| Memory leak | Memory never freed | RAII, GC |
| Buffer overflow | Write past buffer | Bounds checking |
| Dangling pointer | Pointer to freed memory | Lifetime tracking |
| Data race | Concurrent unsynchronized access | Ownership, Sync |

---

## 2. Safety Spectrum

```text
Manual (C) → Smart Pointers (C++) → Ownership (Rust) → GC (Go, Java)

Less safe                                              More safe
More control                                           Less control
```

---

# Pattern 1: RAII in C++

## Resource Acquisition Is Initialization

Resource lifetime is tied to object lifetime.

```cpp
#include <memory>
#include <fstream>
#include <mutex>

// File handle with RAII
class FileHandle {
public:
    explicit FileHandle(const std::string& path)
        : file_(path) {
        if (!file_.is_open()) {
            throw std::runtime_error("Failed to open file");
        }
    }

    ~FileHandle() = default;

    FileHandle(const FileHandle&) = delete;
    FileHandle& operator=(const FileHandle&) = delete;

    FileHandle(FileHandle&&) = default;
    FileHandle& operator=(FileHandle&&) = default;

    void write(const std::string& data) {
        file_ << data;
    }

private:
    std::fstream file_;
};
```

## RAII for Mutexes

```cpp
class Database {
public:
    void update(const std::string& key, const std::string& value) {
        std::lock_guard<std::mutex> lock(mutex_);
        data_[key] = value;
    }

private:
    std::mutex mutex_;
    std::map<std::string, std::string> data_;
};
```

## Transaction Rollback Pattern

```cpp
template<typename T>
class Transaction {
public:
    explicit Transaction(T& target)
        : target_(target), backup_(target), committed_(false) {}

    ~Transaction() {
        if (!committed_) {
            target_ = backup_;
        }
    }

    void commit() { committed_ = true; }

private:
    T& target_;
    T backup_;
    bool committed_;
};
```

---

# Pattern 2: Smart Pointers in C++

## unique_ptr

Single ownership model.

```cpp
class Car {
public:
    Car() : engine_(std::make_unique<Engine>()) {}

private:
    std::unique_ptr<Engine> engine_;
};
```

## shared_ptr and weak_ptr

Shared ownership with cycle prevention.

```cpp
class Node {
public:
    std::shared_ptr<Node> next;
    std::weak_ptr<Node> parent;
};
```

## Custom Deleters

```cpp
auto createSocket() {
    int fd = socket(AF_INET, SOCK_STREAM, 0);

    return std::unique_ptr<int, decltype(&Socket::close)>(
        new int(fd),
        &Socket::close
    );
}
```

## Best Practices

### Good

```cpp
auto ptr = std::make_shared<Widget>();
```

### Bad

```cpp
std::shared_ptr<Widget> ptr(new Widget());
```

---

# Pattern 3: Ownership in Rust

## Move Semantics

```rust
fn move_example() {
    let s1 = String::from("hello");
    let s2 = s1;

    println!("{}", s2);
}
```

## Borrowing

```rust
fn calculate_length(s: &String) -> usize {
    s.len()
}
```

## Mutable Borrowing

```rust
fn change(s: &mut String) {
    s.push_str(", world");
}
```

## Lifetimes

```rust
fn longest<'a>(x: &'a str, y: &'a str) -> &'a str {
    if x.len() > y.len() { x } else { y }
}
```

## Interior Mutability

```rust
use std::cell::{Cell, RefCell};

struct Stats {
    count: Cell<i32>,
    data: RefCell<Vec<String>>,
}
```

## Rc and Arc

### Rc

Shared ownership in single-threaded environments.

```rust
use std::rc::Rc;
```

### Arc

Thread-safe shared ownership.

```rust
use std::sync::Arc;
```

---

# Pattern 4: Safe Resource Management in C

## goto cleanup Pattern

```c
int process_file(const char* path) {
    FILE* file = NULL;
    char* buffer = NULL;
    int result = -1;

    file = fopen(path, "r");
    if (!file) goto cleanup;

    buffer = malloc(1024);
    if (!buffer) goto cleanup;

    result = 0;

cleanup:
    if (buffer) free(buffer);
    if (file) fclose(file);

    return result;
}
```

## Opaque Pointer Pattern

```c
typedef struct Context Context;

Context* context_create(void);
void context_destroy(Context* ctx);
```

## Cleanup Attribute

```c
#define AUTO_FREE __attribute__((cleanup(auto_free_func)))
```

---

# Pattern 5: Bounds Checking

## C++ Safe Containers

Prefer containers over raw arrays.

```cpp
std::vector<int> vec = {1, 2, 3};

int val = vec.at(2);
```

## std::span

```cpp
std::span<int> view(vec);
```

## Rust Bounds Checking

```rust
match vec.get(10) {
    Some(val) => println!("Got {}", val),
    None => println!("Index out of bounds"),
}
```

---

# Pattern 6: Preventing Data Races

## C++ Thread Safety

### Atomic Operations

```cpp
std::atomic<int> count_{0};
```

### Shared Mutex

```cpp
std::shared_mutex mutex_;
```

## Rust Compile-Time Race Prevention

### Atomic Types

```rust
use std::sync::atomic::{AtomicI32, Ordering};
```

### Mutex

```rust
use std::sync::{Arc, Mutex};
```

### RwLock

```rust
use std::sync::RwLock;
```

---

# Best Practices

## Do's

- Prefer RAII
- Use smart pointers
- Understand ownership
- Check bounds
- Use sanitizers and debugging tools
- Minimize unsafe code
- Prefer immutable data where possible

## Don'ts

- Don't use raw pointers unnecessarily
- Don't return references to local variables
- Don't ignore compiler warnings
- Don't assume thread safety
- Don't bypass ownership rules

---

# Debugging Tools

## AddressSanitizer

```bash
clang++ -fsanitize=address -g source.cpp
```

## ThreadSanitizer

```bash
clang++ -fsanitize=thread -g source.cpp
```

## Valgrind

```bash
valgrind --leak-check=full ./program
```

## Rust Miri

```bash
cargo +nightly miri run
```

---

# Recommendations by Language

| Language | Safety Model | Best Use Case |
|---|---|---|
| C | Manual memory management | Embedded systems |
| C++ | RAII + smart pointers | High-performance systems |
| Rust | Ownership + borrow checker | Safe systems programming |
| Go | Garbage collection | Backend services |
| Java | Garbage collection | Enterprise applications |

---

# Key Principles

1. Tie resource lifetime to scope
2. Make ownership explicit
3. Prefer deterministic cleanup
4. Use compile-time guarantees when possible
5. Minimize shared mutable state
6. Validate bounds and inputs
7. Use tooling aggressively
