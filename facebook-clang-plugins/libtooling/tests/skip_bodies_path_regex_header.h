// Copyright (c) Facebook, Inc. and its affiliates.
//
// This source code is licensed under the MIT license found in the
// LICENSE file in the root directory of this source tree.

inline int header_body() { return 7; }

#define DEFINE_MAIN_BODY(name) int name() { return 9; }
