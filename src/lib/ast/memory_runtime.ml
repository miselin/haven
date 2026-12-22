(* Kept with the compiler so binary linking needs no installed runtime path. *)
let source =
  {haven|
#define _POSIX_C_SOURCE 200112L
#include <stdatomic.h>
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <limits.h>
#include <unistd.h>

typedef void (*haven_visit)(void *, int);
typedef struct haven_header haven_header;
struct haven_header {
  _Atomic size_t strong, weak;
  void *payload;
  void *allocation;
  size_t bytes, stride, count, roots, pins, alignment;
  haven_visit visit;
  haven_header *next, *work;
  unsigned marked;
};
/* GC values are stable header handles. Only scoped, pinned borrows expose payloads.
   GC state is single-mutator. Strong RC values remain nonmoving payload pointers. */
static haven_header *haven_gc_objects, *haven_gc_work;
static size_t haven_gc_bytes, haven_gc_count, haven_gc_limit = 1024 * 1024;
static _Atomic size_t haven_rc_count;

static haven_header *haven_header_of(void *p) {
  return p ? ((haven_header **)p)[-1] : NULL;
}
static void haven_visit_elements(haven_header *h, int trace) {
  if (h->visit)
    for (size_t i = 0; i < h->count; ++i)
      h->visit((char *)h->payload + i * h->stride, trace);
}
void __haven_gc_mark(void *p) {
  haven_header *h = p;
  if (h && !h->marked) {
    h->marked = 1;
    h->work = haven_gc_work;
    haven_gc_work = h;
  }
}
void __haven_gc_collect(void) {
  for (haven_header *h = haven_gc_objects; h; h = h->next)
    if (h->roots || h->pins) __haven_gc_mark(h);
  while (haven_gc_work) {
    haven_header *h = haven_gc_work;
    haven_gc_work = h->work;
    haven_visit_elements(h, 1);
  }
  haven_header **slot = &haven_gc_objects;
  while (*slot) {
    haven_header *h = *slot;
    if (h->marked) { h->marked = 0; slot = &h->next; }
    else {
      *slot = h->next;
      haven_gc_bytes -= h->bytes;
      --haven_gc_count;
      free(h->allocation);
      free(h);
    }
  }
  haven_gc_limit = haven_gc_bytes > (SIZE_MAX - 1024 * 1024) / 2
    ? SIZE_MAX : haven_gc_bytes * 2 + 1024 * 1024;
}
static int haven_gc_edge(void *slot) {
  uintptr_t address = (uintptr_t)slot;
  for (haven_header *h = haven_gc_objects; h; h = h->next) {
    uintptr_t start = (uintptr_t)h->payload;
    if (address >= start && address - start < h->bytes) return 1;
  }
  return 0;
}
/* Fatal paths use fixed messages and write(2), without allocating or unwinding. */
static void haven_fatal(const char *message, size_t bytes) {
  (void)write(STDERR_FILENO, message, bytes);
  abort();
}
void __haven_allocation_abort(void) {
  static const char message[] = "Haven: allocation failed\n";
  haven_fatal(message, sizeof(message) - 1);
}
void __haven_require_pointer(void *p) {
  if (!p) {
    static const char message[] = "Haven: nil dereference\n";
    haven_fatal(message, sizeof(message) - 1);
  }
}
void *__haven_gc_pin(void *handle) {
  if (!handle) return NULL;
  haven_header *h = handle;
  if (h->pins == SIZE_MAX) abort();
  ++h->pins;
  return h->payload;
}
void __haven_gc_unpin(void *handle) {
  haven_header *h = handle;
  if (!h) return;
  if (!h->pins) abort();
  --h->pins;
}
void __haven_gc_ref(void *p) {
  haven_header *h = p;
  if (h) { if (h->roots == SIZE_MAX) abort(); ++h->roots; }
}
void __haven_gc_unref(void *p) {
  haven_header *h = p;
  if (h) { if (!h->roots) abort(); --h->roots; }
}
/* Storage in the traced heap is an edge, never an external root. */
void __haven_gc_unref_slot(void *slot, void *p) {
  if (!haven_gc_edge(slot)) __haven_gc_unref(p);
}
void __haven_gc_finish_store(void *slot, void *p) {
  if (haven_gc_edge(slot)) __haven_gc_unref(p);
}
void __haven_gc_move_out(void *slot, void *p) {
  if (haven_gc_edge(slot)) __haven_gc_ref(p);
}
static void haven_increment(_Atomic size_t *counter) {
  size_t n = atomic_load_explicit(counter, memory_order_relaxed);
  do { if (!n || n == SIZE_MAX) abort(); }
  while (!atomic_compare_exchange_weak_explicit(counter, &n, n + 1,
    memory_order_relaxed, memory_order_relaxed));
}
void __haven_rc_ref(void *p) {
  haven_header *h = haven_header_of(p);
  if (h) haven_increment(&h->strong);
}
void __haven_weak_ref(void *weak) {
  haven_header *h = weak;
  if (h) haven_increment(&h->weak);
}
void __haven_weak_unref(void *weak) {
  haven_header *h = weak;
  if (h && atomic_fetch_sub_explicit(&h->weak, 1, memory_order_acq_rel) == 1)
    free(h);
}
void __haven_rc_unref(void *p) {
  haven_header *h = haven_header_of(p);
  if (!h) return;
  if (atomic_fetch_sub_explicit(&h->strong, 1, memory_order_acq_rel) == 1) {
    haven_visit_elements(h, 0);
    free(h->allocation);
    h->payload = NULL;
    atomic_fetch_sub_explicit(&haven_rc_count, 1, memory_order_relaxed);
    __haven_weak_unref(h); /* release the implicit weak count */
  }
}
void *__haven_downgrade(void *p) {
  haven_header *h = haven_header_of(p);
  __haven_weak_ref(h);
  return h;
}
void *__haven_upgrade(void *weak) {
  haven_header *h = weak;
  if (!h) return NULL;
  size_t n = atomic_load_explicit(&h->strong, memory_order_relaxed);
  while (n) {
    if (n == SIZE_MAX) abort();
    if (atomic_compare_exchange_weak_explicit(&h->strong, &n, n + 1,
          memory_order_acquire, memory_order_relaxed)) return h->payload;
  }
  return NULL;
}
#ifdef HAVEN_MEMORY_TESTING
static int haven_test_fail_bookkeeping;
void __haven_gc_test_fail_bookkeeping(int enabled) { haven_test_fail_bookkeeping = enabled; }
#endif
/* Keep fallible manual allocation opaque to LLVM allocation elision. */
void *__haven_manual_alloc(size_t count, size_t stride) {
#ifdef HAVEN_MEMORY_TESTING
  extern void *haven_test_manual_calloc(size_t, size_t);
  return haven_test_manual_calloc(count, stride);
#else
  return calloc(count, stride);
#endif
}
void *__haven_managed_alloc(size_t stride, size_t alignment, size_t count,
                           haven_visit visit, int gc) {
  if (!stride || !count || count > SIZE_MAX / stride) return NULL;
  size_t bytes = stride * count;
  if (alignment < sizeof(void *)) alignment = sizeof(void *);
  if ((alignment & (alignment - 1)) || bytes > SIZE_MAX - alignment)
    return NULL;
  if (gc && (bytes > haven_gc_limit || haven_gc_bytes > haven_gc_limit - bytes))
    __haven_gc_collect();
  haven_header *h = calloc(1, sizeof(*h));
  if (!h) return NULL;
  size_t total = bytes + alignment;
  void *allocation = NULL;
  if (posix_memalign(&allocation, alignment, total)) {
    if (gc) __haven_gc_collect();
    if (posix_memalign(&allocation, alignment, total)) { free(h); return NULL; }
  }
  /* Reserve one aligned unit before the payload for its control-block link. */
  h->payload = (char *)allocation + alignment;
  h->allocation = allocation;
  h->bytes = bytes; h->stride = stride; h->count = count; h->visit = visit;
  h->alignment = alignment;
  ((haven_header **)h->payload)[-1] = h;
  memset(h->payload, 0, bytes);
  atomic_init(&h->strong, 1); atomic_init(&h->weak, 1);
  if (gc) {
#ifdef HAVEN_MEMORY_TESTING
    if (haven_test_fail_bookkeeping) { free(allocation); free(h); return NULL; }
#endif
    if (haven_gc_bytes > SIZE_MAX - bytes) {
      free(allocation); free(h); return NULL;
    }
    h->roots = 1; h->next = haven_gc_objects; haven_gc_objects = h;
    haven_gc_bytes += bytes; ++haven_gc_count;
  } else atomic_fetch_add_explicit(&haven_rc_count, 1, memory_order_relaxed);
  return gc ? (void *)h : h->payload;
}
size_t __haven_cstr_length(const void *payload) { return payload ? strlen(payload) : 0; }
void *__haven_cstr_at(void *payload, size_t index) {
  if (!payload || index >= strlen(payload)) {
    static const char message[] = "Haven: collection index out of bounds\n";
    haven_fatal(message, sizeof(message)-1);
  }
  return (char*)payload+index;
}
/* Opaque collection payload. kind: 0 manual, 1 RC, 2 GC, -1 static text. */
typedef struct {
  void *buffer;
  size_t length, capacity, stride, alignment;
  haven_visit visit, copy;
  int kind;
} haven_sequence;
static size_t haven_manual_sequences;
#ifdef HAVEN_MEMORY_TESTING
static int haven_sequence_fail_buffers;
void __haven_collection_test_fail_buffers(int enabled) { haven_sequence_fail_buffers=enabled; }
#endif
void __haven_sequence_visit(void *payload, int trace) {
  haven_sequence *s = payload;
  if (s->kind == 2) { if (trace) __haven_gc_mark(s->buffer); }
  else if (s->kind == 1) __haven_rc_unref(s->buffer);
}
static void *haven_sequence_data(haven_sequence *s) {
  return s->kind == 2 && s->buffer ? ((haven_header *)s->buffer)->payload : s->buffer;
}
void *__haven_sequence_new(size_t stride, size_t alignment, haven_visit visit,
                          haven_visit copy, int kind) {
  void *owner = kind == 0 ? __haven_manual_alloc(1, sizeof(haven_sequence)) :
    __haven_managed_alloc(sizeof(haven_sequence), _Alignof(haven_sequence), 1,
                         __haven_sequence_visit, kind == 2);
  if (!owner) return NULL;
  haven_sequence *s = kind == 2 ? ((haven_header *)owner)->payload : owner;
  s->stride = stride; s->alignment = alignment; s->visit = visit;
  s->copy = copy; s->kind = kind;
  if (!kind) ++haven_manual_sequences;
  return owner;
}
void __haven_sequence_free(void *payload) {
  if (!payload) return;
  haven_sequence *s = payload;
  if (s->kind) abort();
  free(s->buffer); free(s); --haven_manual_sequences;
}
size_t __haven_manual_sequence_live_objects(void) { return haven_manual_sequences; }
size_t __haven_sequence_length(void *payload) {
  return payload ? ((haven_sequence *)payload)->length : 0;
}
int __haven_sequence_reserve(void *payload, size_t capacity) {
  if (!payload) return 0;
  haven_sequence *s = payload;
  if (capacity <= s->capacity) return 1;
  if (!s->stride || capacity > SIZE_MAX / s->stride) return 0;
#ifdef HAVEN_MEMORY_TESTING
  if (haven_sequence_fail_buffers) return 0;
#endif
  void *buffer = s->kind == 0 ? __haven_manual_alloc(capacity, s->stride) :
    __haven_managed_alloc(s->stride, s->alignment, capacity, s->visit, s->kind == 2);
  if (!buffer) return 0;
  void *dest = s->kind == 2 ? ((haven_header *)buffer)->payload : buffer;
  void *old = s->buffer, *data = haven_sequence_data(s);
  if (s->length) memcpy(dest, data, s->length * s->stride);
  /* Transfer owned slots; the old RC buffer must not drop them a second time. */
  if (s->kind == 1 && s->length) memset(data, 0, s->length * s->stride);
  s->buffer = buffer; s->capacity = capacity;
  if (s->kind == 2) __haven_gc_unref(buffer); /* published as a traced edge */
  else if (s->kind == 1) __haven_rc_unref(old);
  else free(old);
  return 1;
}
int __haven_sequence_append(void *payload, void *element) {
  if (!payload) return 0;
  haven_sequence *s = payload;
  if (s->length == SIZE_MAX) return 0;
  if (s->length == s->capacity) {
    size_t cap = s->capacity ? s->capacity : 4;
    if (cap <= s->length) cap = cap <= SIZE_MAX / 2 ? cap * 2 : s->length + 1;
    if (!__haven_sequence_reserve(s, cap)) return 0;
  }
  void *slot = (char *)haven_sequence_data(s) + s->length * s->stride;
  memcpy(slot, element, s->stride);
  if (s->copy) s->copy(slot, 0);
  ++s->length;
  return 1;
}
void *__haven_sequence_at(void *payload, size_t index) {
  haven_sequence *s = payload;
  if (!s || index >= s->length) {
    static const char message[] = "Haven: collection index out of bounds\n";
    haven_fatal(message, sizeof(message) - 1);
  }
  return (char *)haven_sequence_data(s) + index * s->stride;
}
int __haven_sequence_get(void *payload, size_t index, void *out) {
  haven_sequence *s = payload;
  if (!s || index >= s->length) return 0;
  memcpy(out, (char *)haven_sequence_data(s) + index * s->stride, s->stride);
  if (s->copy) s->copy(out, 0); /* out is stack storage, so GC handles become roots */
  return 1;
}
int __haven_sequence_set(void *payload, size_t index, void *element, void *old) {
  haven_sequence *s = payload;
  if (!s || index >= s->length) return 0;
  void *slot = (char *)haven_sequence_data(s) + index * s->stride;
  memcpy(old, slot, s->stride);
  memcpy(slot, element, s->stride);
  if (s->copy) s->copy(slot, 0);
  /* Publish first: dropping an old RC element may invoke user code. */
  if (s->kind == 1 && s->visit) s->visit(old, 0);
  return 1;
}
void *__haven_sequence_clone(haven_sequence *src, size_t stride, size_t alignment,
                            haven_visit visit, haven_visit copy, int kind) {
  if (!src) return NULL;
  void *owner = __haven_sequence_new(stride, alignment, visit, copy, kind);
  if (!owner) return NULL;
  haven_sequence *dest = kind == 2 ? __haven_gc_pin(owner) : owner;
  if (!__haven_sequence_reserve(dest, src->length)) {
    if (kind == 2) { __haven_gc_unpin(owner); __haven_gc_unref(owner); __haven_gc_collect(); }
    else if (kind == 1) __haven_rc_unref(owner);
    else __haven_sequence_free(owner);
    return NULL;
  }
  for (size_t i = 0; i < src->length; ++i) {
    void *slot = (char *)haven_sequence_data(dest) + i * stride;
    memcpy(slot, (char *)haven_sequence_data(src) + i * stride, stride);
    if (copy) copy(slot, 0);
  }
  dest->length = src->length;
  if (kind == 2) __haven_gc_unpin(owner);
  return owner;
}
static int haven_scalar(uint32_t c) { return c <= 0x10ffff && (c < 0xd800 || c > 0xdfff); }
static int haven_decode(const unsigned char *p, size_t n, size_t *i, uint32_t *out) {
  uint32_t c = p[(*i)++]; unsigned count; uint32_t minimum;
  if (c < 0x80) { *out = c; return 1; }
  if (c >= 0xc2 && c <= 0xdf) { count=1; c &= 0x1f; minimum=0x80; }
  else if (c >= 0xe0 && c <= 0xef) { count=2; c &= 0xf; minimum=0x800; }
  else if (c >= 0xf0 && c <= 0xf4) { count=3; c &= 7; minimum=0x10000; }
  else return 0;
  if (count > n-*i) return 0;
  while (count--) { unsigned b=p[(*i)++]; if ((b & 0xc0)!=0x80) return 0; c=(c<<6)|(b&0x3f); }
  if (c < minimum || !haven_scalar(c)) return 0;
  *out=c; return 1;
}
/* Copy/convert into a newly owned immutable text object. encoding: 0 copy,
   1 UTF-8 decode bytes -> str, 2 UTF-8 encode str -> cstr (reject U+0000). */
static void *haven_text_copy(void *input, int source_bytes, int target_bytes,
                             int encoding, int kind, size_t n) {
  haven_sequence *src = source_bytes ? NULL : input;
  size_t count = 0;
  if (encoding == 1) {
    size_t i=0; uint32_t c;
    while (i<n) { if (!haven_decode(input,n,&i,&c)) return NULL; ++count; }
  } else if (encoding == 2) {
    const uint32_t *p = src ? haven_sequence_data(src) : NULL;
    for (size_t i=0;i<n;++i) {
      uint32_t c=p[i]; if (!haven_scalar(c) || !c) return NULL;
      size_t add=c<0x80?1:c<0x800?2:c<0x10000?3:4;
      if (count>SIZE_MAX-add) return NULL; count+=add;
    }
  } else count=n;
  if (target_bytes && count==SIZE_MAX) return NULL;
  void *owner=__haven_sequence_new(target_bytes?1:4, target_bytes?1:4, NULL,NULL,kind);
  if (!owner) return NULL;
  haven_sequence *dest=kind==2?__haven_gc_pin(owner):owner;
  size_t capacity=count+(target_bytes?1:0);
  if (capacity && !__haven_sequence_reserve(dest,capacity)) {
    if (kind==2) {__haven_gc_unpin(owner);__haven_gc_unref(owner);__haven_gc_collect();}
    else if(kind==1)__haven_rc_unref(owner);else __haven_sequence_free(owner);
    return NULL;
  }
  void *data=haven_sequence_data(dest);
  if (encoding==1) {
    size_t i=0,j=0;uint32_t c;while(i<n){haven_decode(input,n,&i,&c);((uint32_t*)data)[j++]=c;}
  } else if (encoding==2) {
    const uint32_t *p=src?haven_sequence_data(src):NULL;unsigned char *q=data;size_t j=0;
    for(size_t i=0;i<n;++i){uint32_t c=p[i];
      if(c<0x80)q[j++]=c;
      else if(c<0x800){q[j++]=0xc0|(c>>6);q[j++]=0x80|(c&63);}
      else if(c<0x10000){q[j++]=0xe0|(c>>12);q[j++]=0x80|((c>>6)&63);q[j++]=0x80|(c&63);}
      else{q[j++]=0xf0|(c>>18);q[j++]=0x80|((c>>12)&63);q[j++]=0x80|((c>>6)&63);q[j++]=0x80|(c&63);}
    }
  } else if (n) memcpy(data,source_bytes?input:haven_sequence_data(src),n*(target_bytes?1:4));
  dest->length=count;
  if(kind==2)__haven_gc_unpin(owner);
  return owner;
}
void *__haven_text_new(void *input, int source_bytes, int target_bytes,
                      int encoding, int kind) {
  if (!input) return NULL;
  size_t n = source_bytes ? strlen(input) : ((haven_sequence *)input)->length;
  return haven_text_copy(input,source_bytes,target_bytes,encoding,kind,n);
}
void *__haven_str_from_utf8_bytes(void *input, size_t n, int kind) {
  if (!input || n > PTRDIFF_MAX) return NULL;
  return haven_text_copy(input,1,0,1,kind,n);
}
/* A text lease pins the backing as well as its owning header. */
void *__haven_text_lease(void *owner, int kind, int bytes) {
  if (!owner) return NULL;
  haven_sequence *s=kind==2?__haven_gc_pin(owner):owner;
  if (kind==2) __haven_gc_pin(s->buffer);
  return bytes?haven_sequence_data(s):s;
}
void __haven_text_end_lease(void *owner, int kind) {
  if (!owner || kind!=2) return;
  haven_sequence *s=((haven_header*)owner)->payload;
  __haven_gc_unpin(s->buffer);__haven_gc_unpin(owner);
}

#ifdef HAVEN_MEMORY_TESTING
/* Returns moved payload count. A failed relocation leaves the old allocation intact. */
size_t __haven_gc_test_relocate_selected(int selection) {
  size_t moved = 0;
  for (haven_header *h = haven_gc_objects; h; h = h->next) {
    if (h->pins || (selection==1 && h->visit!=__haven_sequence_visit) ||
        (selection==2 && h->visit==__haven_sequence_visit)) continue;
    void *allocation = NULL;
    if (posix_memalign(&allocation, h->alignment, h->bytes + h->alignment)) continue;
    void *payload = (char *)allocation + h->alignment;
    ((haven_header **)payload)[-1] = h;
    memcpy(payload, h->payload, h->bytes);
    void *old = h->allocation;
    h->allocation = allocation;
    h->payload = payload;
    free(old);
    ++moved;
  }
  return moved;
}
size_t __haven_gc_test_relocate(void) { return __haven_gc_test_relocate_selected(0); }
size_t __haven_gc_test_pins(void) {
  size_t pins = 0;
  for (haven_header *h = haven_gc_objects; h; h = h->next) pins += h->pins;
  return pins;
}
#endif
size_t __haven_gc_live_objects(void) { return haven_gc_count; }
size_t __haven_rc_live_objects(void) {
  return atomic_load_explicit(&haven_rc_count, memory_order_relaxed);
}
|haven}
