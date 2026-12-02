/*
 * Copyright (c) Facebook, Inc. and its affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

#include <stdlib.h>

struct node {
  struct node *next;
  int val;
};

// This hides an equality in the summary as both pointers alias in one of the paths but, due to
// canonicalization, the fact that it depends on a conditional is forgotten
void may_alias(struct node* node, struct node* othernode) {
  if (node == othernode) { return; }
}

void FP_walk_list_may_alias_ok(struct node* node, struct node* othernode) {
  while (node != NULL) {
    // this causes a potential cycle to be detected as a sure cycle due to the issue when
    // summarizing [may_alias]. Technically not quite an FP, more of a latent issue, since passing
    // in a cyclic list at [node] would cause a divergence.
    may_alias(node, othernode);
    node = node->next;
  }
}

void walk_list_once_may_alias_ok(struct node* node, struct node* othernode) {
  while (node != NULL) {
    if (node == othernode) { }
    node = node->next;
  }
}

struct _xmlLink {
  struct _xmlLink* next;
  struct _xmlLink* prev;
  void* data;
};

typedef struct _xmlLink* xmlLinkPtr;

struct _xmlList {
  xmlLinkPtr sentinel;
  void (*linkDeallocator)(xmlLinkPtr);
  int (*linkCompare)(const void*, const void*);
};

typedef struct _xmlList xmlList;

/* Found in Libxml : no bug */
int xmlListSize_ok(xmlList* l) {
  xmlLinkPtr lk;
  int count = 0;

  if (l == 0)
    return (-1);
  for (lk = l->sentinel->next; lk != l->sentinel; lk = lk->next, count++)
    ;
  return count;
}
