# idescriptor-cpp-build

Local, non-published adapter around rust-cpp's `cpp_build` 0.5.11 code generator.
It exposes generation separately from compilation so the generated single C++
translation unit can be built by CMake/Ninja while retaining rust-cpp's exact
`#line`, callback, class, and metadata layout.

The upstream sources are licensed under MIT OR Apache-2.0:
<https://github.com/mystor/rust-cpp>.
