/*
 * Copyright (c) Facebook, Inc. and its affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

static_assert([] {
#pragma pack(push, 1)
  struct PackedRecord {
    char first;
    int second;
  };
#pragma pack(pop)
  return sizeof(PackedRecord) == sizeof(char) + sizeof(int);
}(), "packed layout");

// A generic libc++ comparator check can inspect an incomplete pointee.
// Capture checks the direct binary call and keeps the conversion function.
#define _LIBCPP_DIAGNOSE_WARNING(...) \
  __attribute__((diagnose_if(__VA_ARGS__, "warning")))
namespace std {
template <class> struct diagnostic_key;
template <class Key> struct diagnostic_key<Key* const&> { using type = Key; };
template <class Function, class First, class Second> struct __invokable {
  static constexpr bool value = sizeof(typename diagnostic_key<First>::type) > 0;
};
}
template <class Type> struct Compare {
  bool operator()(const Type&, const Type&) const;
};
template <class _Tp, class _Compare>
_LIBCPP_DIAGNOSE_WARNING(!std::__invokable<_Compare const&, _Tp const&, _Tp const&>::value,
                       "the specified comparator type does not provide a const call operator")
int comparator_check();
template <class Type> struct Container {
  static_assert(sizeof(comparator_check<Type, Compare<Type>>()), "comparator result");
};
struct Key {
  Container<Key*> values;
  explicit operator bool() const { return true; }
};
bool static_assert_function_control(Key& key) {
  static_assert(sizeof(Key) > 0, "complete key");
  return key && true;
}
