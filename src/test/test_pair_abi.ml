open Test_support

let header =
  {|
typedef struct { int x; unsigned int y; } Pair32;
typedef Pair32 (*PairFunction)(Pair32);
Pair32 c_pair(Pair32 p);
Pair32 apply_pair(PairFunction callback, Pair32 p);
int pair_tail(int marker, ...);
Pair32 c_stack(int a, int b, int c, int d, int e, int f, int g, int h, Pair32 p);
|}

let source =
  {|
cimport "api.h";
fn adjust_pair(Pair32 p) -> Pair32 { { p.x + 1, p.y + 2 } }
pub fn haven_pair(Pair32 p) -> Pair32 {
  if p.x < 0 { ret adjust_pair(p); };
  adjust_pair(p)
}
pub impure fn haven_apply(PairFunction callback, Pair32 p) -> Pair32 { callback(p) }
pub fn haven_stack(i32 a, i32 b, i32 c, i32 d, i32 e, i32 f, i32 g, i32 h, Pair32 p) -> Pair32 {
  { p.x + a + b + c + d + e + f + g + h, p.y }
}
type PairOwner = struct { Pair32 value; };
extend PairOwner with {
  construct(Pair32 p) { self->value = p; }
}
pub impure fn sut() -> i32 {
  let Pair32 p = { -17, 4045620583 };
  let a = c_pair(p);
  if a.x != -10 || a.y != 4045620599 { ret 1; };
  let b = apply_pair(haven_pair, p);
  if b.x != -16 || b.y != 4045620585 { ret 2; };
  let c = haven_apply(c_pair, p);
  if c.x != -10 || c.y != 4045620599 { ret 3; };
  if pair_tail(7, p) != 0 { ret 4; };
  let d = c_stack(1,2,3,4,5,6,7,8,p);
  if d.x != 19 || d.y != p.y { ret 5; };
  let owner = rc new! PairOwner(p);
  if owner->value.x != p.x || owner->value.y != p.y { ret 6; };
  let PairFunction callback = haven_pair;
  let e = callback(p);
  if e.x != -16 || e.y != 4045620585 { ret 7; };
  0
}
|}

let harness =
  {|
#include "api.h"
#include <stdarg.h>
extern int sut(void);
extern Pair32 haven_pair(Pair32);
extern Pair32 haven_apply(PairFunction, Pair32);
extern Pair32 haven_stack(int,int,int,int,int,int,int,int,Pair32);
Pair32 c_pair(Pair32 p) { p.x += 7; p.y ^= 16u; return p; }
Pair32 apply_pair(PairFunction callback, Pair32 p) { return callback(p); }
Pair32 c_stack(int a,int b,int c,int d,int e,int f,int g,int h,Pair32 p) {
  p.x += a+b+c+d+e+f+g+h; return p;
}
int pair_tail(int marker, ...) {
  va_list args; va_start(args, marker); Pair32 p=va_arg(args, Pair32); va_end(args);
  return marker != 7 || p.x != -17 || p.y != 4045620583u;
}
int main(void) {
  Pair32 p = {-17,4045620583u};
  Pair32 a = haven_pair(p);
  if (a.x != -16 || a.y != 4045620585u) return 11;
  Pair32 b = haven_apply(c_pair,p);
  if (b.x != -10 || b.y != 4045620599u) return 12;
  Pair32 c = haven_stack(1,2,3,4,5,6,7,8,p);
  if (c.x != 19 || c.y != p.y) return 13;
  return sut();
}
|}

let point_header =
  {|
#include <CoreGraphics/CGGeometry.h>
typedef CGPoint (*PointFunction)(CGPoint);
CGPoint c_point(CGPoint p);
CGPoint apply_point(PointFunction callback, CGPoint p);
CGPoint c_stack(double a,double b,double c,double d,double e,double f,double g,CGPoint p,double after);
int point_tail(int marker, ...);
CGPoint c_special(void);
int point_bits(CGPoint p);
|}

let point_source =
  {|
cimport "api.h";
fn adjust_point(CGPoint p) -> CGPoint { { p.x + 0.5, p.y - 0.25 } }
pub fn haven_identity(CGPoint p) -> CGPoint { p }
pub fn haven_point(CGPoint p) -> CGPoint {
  if p.x < 0.0 { ret adjust_point(p); };
  adjust_point(p)
}
pub fn haven_size(CGSize p) -> CGSize { { p.width + 0.5, p.height - 0.25 } }
pub fn haven_vector(CGVector p) -> CGVector { { p.dx + 0.5, p.dy - 0.25 } }
pub impure fn haven_apply(PointFunction callback, CGPoint p) -> CGPoint { callback(p) }
pub fn haven_stack(f64 a,f64 b,f64 c,f64 d,f64 e,f64 f,f64 g,CGPoint p,f64 after) -> CGPoint {
  { p.x + a + b + c + d + e + f + g, p.y + after }
}
type PointOwner = struct { CGPoint value; };
extend PointOwner with {
  construct(CGPoint p) { self->value = p; }
}
pub impure fn sut() -> i32 {
  let CGPoint p = { -17.5, 1.0000000000000002 };
  let a = c_point(p);
  if a.x != -17.0 || a.y != 0.7500000000000002 { ret 1; };
  let b = apply_point(haven_point, p);
  if b.x != -17.0 || b.y != 0.7500000000000002 { ret 2; };
  let c = haven_apply(c_point, p);
  if c.x != -17.0 || c.y != 0.7500000000000002 { ret 3; };
  let d = c_stack(1.0,2.0,3.0,4.0,5.0,6.0,7.0,p,0.125);
  if d.x != 10.5 || d.y != 1.1250000000000002 { ret 4; };
  if point_tail(7,p,p,0.125) != 0 { ret 5; };
  let owner = rc new! PointOwner(p);
  if owner->value.x != p.x || owner->value.y != p.y { ret 6; };
  let PointFunction callback = haven_point;
  let e = callback(p);
  if e.x != -17.0 || e.y != 0.7500000000000002 { ret 7; };
  if point_bits(haven_identity(c_special())) != 0 { ret 8; };
  if !CGPointEqualToPoint(p,p) || CGPointEqualToPoint(p,a) { ret 9; };
  0
}
|}

let point_harness =
  {|
#include "api.h"
#include <stdarg.h>
#include <stdint.h>
#include <string.h>
_Static_assert(sizeof(CGPoint) == 16 && _Alignof(CGPoint) == 8, "CGPoint layout");
extern int sut(void);
extern CGPoint haven_identity(CGPoint);
extern CGPoint haven_point(CGPoint);
extern CGSize haven_size(CGSize);
extern CGVector haven_vector(CGVector);
extern CGPoint haven_apply(PointFunction,CGPoint);
extern CGPoint haven_stack(double,double,double,double,double,double,double,CGPoint,double);
CGPoint c_point(CGPoint p) { p.x += 0.5; p.y -= 0.25; return p; }
CGPoint apply_point(PointFunction callback, CGPoint p) { return callback(p); }
CGPoint c_stack(double a,double b,double c,double d,double e,double f,double g,CGPoint p,double after) {
  p.x += a+b+c+d+e+f+g; p.y += after; return p;
}
int point_tail(int marker, ...) {
  va_list args; va_start(args,marker);
  CGPoint p=va_arg(args,CGPoint), q=va_arg(args,CGPoint);
  double after=va_arg(args,double); va_end(args);
  return marker != 7 || p.x != -17.5 || p.y != 1.0000000000000002 ||
    q.x != p.x || q.y != p.y || after != 0.125;
}
CGPoint c_special(void) {
  const uint64_t bits[2] = {UINT64_C(0x8000000000000000), UINT64_C(0x7ff8000012345678)};
  CGPoint p; memcpy(&p,bits,sizeof p); return p;
}
int point_bits(CGPoint p) {
  uint64_t bits[2]; memcpy(bits,&p,sizeof p);
  return bits[0] != UINT64_C(0x8000000000000000) || bits[1] != UINT64_C(0x7ff8000012345678);
}
int main(void) {
  CGPoint p = {-17.5,1.0000000000000002};
  CGPoint a = haven_point(p);
  if (a.x != -17.0 || a.y != 0.7500000000000002) return 11;
  CGPoint b = haven_apply(c_point,p);
  if (b.x != -17.0 || b.y != 0.7500000000000002) return 12;
  CGPoint c = haven_stack(1,2,3,4,5,6,7,p,0.125);
  if (c.x != 10.5 || c.y != 1.1250000000000002) return 13;
  CGSize s = haven_size((CGSize){p.x,p.y});
  CGVector v = haven_vector((CGVector){p.x,p.y});
  if (s.width != a.x || s.height != a.y || v.dx != a.x || v.dy != a.y) return 14;
  if (point_bits(haven_identity(c_special()))) return 15;
  return sut();
}
|}

let rect_header =
  {|
#include <CoreGraphics/CGGeometry.h>
typedef CGRect (*RectFunction)(CGRect);
CGRect c_rect(CGRect r);
CGRect apply_rect(RectFunction callback, CGRect r);
CGRect c_stack(double a,double b,double c,double d,double e,CGRect r,double after);
int rect_tail(int marker, ...);
CGRect c_special(void);
int rect_bits(CGRect r);
|}

let rect_source =
  {|
cimport "api.h";
fn adjust_rect(CGRect r) -> CGRect {
  { { r.origin.x + 0.5, r.origin.y - 0.25 },
    { r.size.width + 1.0, r.size.height - 2.0 } }
}
pub fn haven_identity(CGRect r) -> CGRect { r }
pub fn haven_rect(CGRect r) -> CGRect { adjust_rect(r) }
pub impure fn haven_apply(RectFunction callback, CGRect r) -> CGRect { callback(r) }
pub fn haven_stack(f64 a,f64 b,f64 c,f64 d,f64 e,CGRect r,f64 after) -> CGRect {
  { { r.origin.x + a + b + c + d + e, r.origin.y + after }, r.size }
}
type RectOwner = struct { CGRect value; };
extend RectOwner with {
  construct(CGRect r) { self->value = r; }
}
pub impure fn sut() -> i32 {
  let CGRect r = { { -17.5, 1.0000000000000002 }, { 3.25, 8.5 } };
  let a = c_rect(r);
  if a.origin.x != -17.0 || a.origin.y != 0.7500000000000002 ||
     a.size.width != 4.25 || a.size.height != 6.5 { ret 1; };
  let b = apply_rect(haven_rect, r);
  if b.origin.x != a.origin.x || b.size.height != a.size.height { ret 2; };
  let c = haven_apply(c_rect, r);
  if c.origin.x != a.origin.x || c.size.width != a.size.width { ret 3; };
  let d = c_stack(1.0,2.0,3.0,4.0,5.0,r,0.125);
  if d.origin.x != -2.5 || d.origin.y != 1.1250000000000002 ||
     d.size.width != r.size.width { ret 4; };
  if rect_tail(7,r,r,0.125) != 0 { ret 5; };
  let owner = rc new! RectOwner(r);
  if owner->value.origin.x != r.origin.x ||
     owner->value.size.height != r.size.height { ret 6; };
  let RectFunction callback = haven_rect;
  let e = callback(r);
  if e.origin.x != a.origin.x || e.size.height != a.size.height { ret 7; };
  if rect_bits(haven_identity(c_special())) != 0 { ret 8; };
  if !CGRectContainsPoint(r,r.origin) { ret 9; };
  0
}
|}

let rect_harness =
  {|
#include "api.h"
#include <stdarg.h>
#include <stdint.h>
#include <string.h>
_Static_assert(sizeof(CGRect) == 32 && _Alignof(CGRect) == 8, "CGRect layout");
extern int sut(void);
extern CGRect haven_identity(CGRect);
extern CGRect haven_rect(CGRect);
extern CGRect haven_apply(RectFunction,CGRect);
extern CGRect haven_stack(double,double,double,double,double,CGRect,double);
CGRect c_rect(CGRect r) {
  r.origin.x += 0.5; r.origin.y -= 0.25;
  r.size.width += 1.0; r.size.height -= 2.0; return r;
}
CGRect apply_rect(RectFunction callback, CGRect r) { return callback(r); }
CGRect c_stack(double a,double b,double c,double d,double e,CGRect r,double after) {
  r.origin.x += a+b+c+d+e; r.origin.y += after; return r;
}
int rect_tail(int marker, ...) {
  va_list args; va_start(args,marker);
  CGRect r=va_arg(args,CGRect), s=va_arg(args,CGRect);
  double after=va_arg(args,double); va_end(args);
  return marker != 7 || r.origin.x != -17.5 || r.origin.y != 1.0000000000000002 ||
    r.size.width != 3.25 || r.size.height != 8.5 ||
    s.origin.x != r.origin.x || s.size.height != r.size.height || after != 0.125;
}
CGRect c_special(void) {
  const uint64_t bits[4] = {UINT64_C(0x8000000000000000), UINT64_C(0x7ff8000012345678),
                            UINT64_C(0x3ff0000000000000), UINT64_C(0x4000000000000000)};
  CGRect r; memcpy(&r,bits,sizeof r); return r;
}
int rect_bits(CGRect r) {
  uint64_t bits[4]; memcpy(bits,&r,sizeof r);
  return bits[0] != UINT64_C(0x8000000000000000) ||
    bits[1] != UINT64_C(0x7ff8000012345678) ||
    bits[2] != UINT64_C(0x3ff0000000000000) ||
    bits[3] != UINT64_C(0x4000000000000000);
}
int main(void) {
  CGRect r = {{-17.5,1.0000000000000002},{3.25,8.5}};
  CGRect a = haven_rect(r);
  if (a.origin.x != -17.0 || a.origin.y != 0.7500000000000002 ||
      a.size.width != 4.25 || a.size.height != 6.5) return 11;
  CGRect b = haven_apply(c_rect,r);
  if (b.origin.x != a.origin.x || b.size.height != a.size.height) return 12;
  CGRect c = haven_stack(1,2,3,4,5,r,0.125);
  if (c.origin.x != -2.5 || c.origin.y != 1.1250000000000002) return 13;
  if (rect_bits(haven_identity(c_special()))) return 14;
  return sut();
}
|}

let range_header =
  {|
#include <CoreFoundation/CFString.h>
typedef CFRange (*RangeFunction)(CFRange);
CFRange c_range(CFRange r);
CFRange apply_range(RangeFunction callback, CFRange r);
CFRange c_stack(long a,long b,long c,long d,long e,long f,long g,CFRange r,long after);
int range_tail(int marker, ...);
CFStringRef range_text(void);
CFStringRef range_needle(void);
typedef unsigned long UnsignedIndex;
typedef UnsignedIndex UnsignedChain;
typedef struct { CFIndex location; UnsignedChain bits; } Mixed64;
typedef struct { UnsignedChain first; UnsignedIndex second; } Unsigned64;
Mixed64 c_mixed(Mixed64 r);
Unsigned64 c_unsigned(Unsigned64 r);
|}

let range_source =
  {|
cimport "api.h";
fn adjust_range(CFRange r) -> CFRange { { r.location + 1, r.length - 2 } }
pub fn haven_range(CFRange r) -> CFRange {
  if r.location < 0 { ret adjust_range(r); };
  adjust_range(r)
}
pub impure fn haven_apply(RangeFunction callback, CFRange r) -> CFRange { callback(r) }
pub fn haven_stack(i64 a,i64 b,i64 c,i64 d,i64 e,i64 f,i64 g,CFRange r,i64 after) -> CFRange {
  { r.location + a+b+c+d+e+f+g, r.length + after }
}
pub fn haven_mixed(Mixed64 r) -> Mixed64 { r }
pub fn haven_unsigned(Unsigned64 r) -> Unsigned64 { r }
type RangeOwner = struct { CFRange value; };
extend RangeOwner with {
  construct(CFRange r) { self->value = r; }
}
pub impure fn sut() -> i32 {
  let CFRange r = { -20015998343868, 20015998343868 };
  let a = c_range(r);
  if a.location != r.location + 1 || a.length != r.length - 2 { ret 1; };
  let b = apply_range(haven_range,r);
  if b.location != a.location || b.length != a.length { ret 2; };
  let c = haven_apply(c_range,r);
  if c.location != a.location || c.length != a.length { ret 3; };
  let d = c_stack(1,2,3,4,5,6,7,r,31);
  if d.location != r.location + 28 || d.length != r.length + 31 { ret 4; };
  if range_tail(7,r,r,31) != 0 { ret 5; };
  let owner = rc new! RangeOwner(r);
  if owner->value.location != r.location || owner->value.length != r.length { ret 6; };
  let RangeFunction callback = haven_range;
  let e = callback(r);
  if e.location != a.location || e.length != a.length { ret 7; };
  let found = CFStringFind(range_text(),range_needle(),0);
  if found.location != 3 || found.length != 6 { ret 8; };
  if CFStringCompareWithOptions(range_text(),range_needle(),found,0) != 0 { ret 9; };
  let u64 bits = (as<u64>(0xfedcba98) << 32) | as<u64>(0x76543210);
  let Mixed64 mixed = { r.location, bits };
  let m = c_mixed(mixed);
  if m.location != r.location || m.bits != bits { ret 10; };
  let Unsigned64 unsigned = { bits, bits >> 1 };
  let u = c_unsigned(unsigned);
  if u.first != bits || u.second != bits >> 1 { ret 11; };
  0
}
|}

let range_harness =
  {|
#include "api.h"
#include <stdarg.h>
#include <stdint.h>
_Static_assert(sizeof(CFRange) == 16 && _Alignof(CFRange) == 8, "CFRange layout");
extern int sut(void);
extern CFRange haven_range(CFRange);
extern CFRange haven_apply(RangeFunction,CFRange);
extern CFRange haven_stack(long,long,long,long,long,long,long,CFRange,long);
extern Mixed64 haven_mixed(Mixed64);
extern Unsigned64 haven_unsigned(Unsigned64);
CFRange c_range(CFRange r) { ++r.location; r.length-=2; return r; }
CFRange apply_range(RangeFunction callback, CFRange r) { return callback(r); }
CFRange c_stack(long a,long b,long c,long d,long e,long f,long g,CFRange r,long after) {
  r.location+=a+b+c+d+e+f+g; r.length+=after; return r;
}
int range_tail(int marker, ...) {
  va_list args; va_start(args,marker);
  CFRange r=va_arg(args,CFRange), s=va_arg(args,CFRange);
  long after=va_arg(args,long); va_end(args);
  return marker != 7 || r.location != -20015998343868L || r.length != 20015998343868L ||
    s.location != r.location || s.length != r.length || after != 31;
}
CFStringRef range_text(void) { return CFSTR("abcneedlezzz"); }
CFStringRef range_needle(void) { return CFSTR("needle"); }
Mixed64 c_mixed(Mixed64 r) { return r; }
Unsigned64 c_unsigned(Unsigned64 r) { return r; }
int main(void) {
  CFRange r={-20015998343868L,20015998343868L};
  CFRange a=haven_range(r), b=haven_apply(c_range,r);
  if (a.location != r.location+1 || a.length != r.length-2 ||
      b.location != a.location || b.length != a.length) return 21;
  CFRange c=haven_stack(1,2,3,4,5,6,7,r,31);
  if (c.location != r.location+28 || c.length != r.length+31) return 22;
  Mixed64 m=haven_mixed((Mixed64){r.location,UINT64_C(0xfedcba9876543210)});
  Unsigned64 u=haven_unsigned((Unsigned64){m.bits,m.bits>>1});
  if (m.location != r.location || m.bits != UINT64_C(0xfedcba9876543210) ||
      u.first != m.bits || u.second != m.bits>>1) return 23;
  return sut();
}
|}

let cairo_header include_dir =
  Printf.sprintf
    {|#include "%s/cairo/cairo.h"
typedef cairo_rectangle_t (*RectangleFunction)(cairo_rectangle_t);
cairo_rectangle_t c_rectangle(cairo_rectangle_t r);
cairo_rectangle_t apply_rectangle(RectangleFunction callback, cairo_rectangle_t r);
|}
    include_dir

let cairo_source =
  {|
cimport "api.h";
pub fn haven_rectangle(cairo_rectangle_t r) -> cairo_rectangle_t {
  { r.x + 0.5, r.y - 0.25, r.width + 1.0, r.height - 2.0 }
}
pub impure fn haven_apply(RectangleFunction callback, cairo_rectangle_t r) -> cairo_rectangle_t {
  callback(r)
}
pub impure fn sut() -> i32 {
  let cairo_rectangle_t r = { 1.25, 2.5, 3.75, 4.5 };
  let a = c_rectangle(r);
  if a.x != 1.75 || a.y != 2.25 || a.width != 4.75 || a.height != 2.5 { ret 1; };
  let b = apply_rectangle(haven_rectangle,r);
  if b.x != a.x || b.y != a.y || b.width != a.width || b.height != a.height { ret 2; };
  let c = haven_apply(c_rectangle,r);
  if c.x != a.x || c.y != a.y || c.width != a.width || c.height != a.height { ret 3; };
  if cairo_version() <= 0 { ret 4; };
  0
}
|}

let cairo_harness =
  {|
#include "api.h"
_Static_assert(sizeof(cairo_rectangle_t) == 32 && _Alignof(cairo_rectangle_t) == 8,
               "cairo rectangle layout");
extern int sut(void);
extern cairo_rectangle_t haven_rectangle(cairo_rectangle_t);
extern cairo_rectangle_t haven_apply(RectangleFunction,cairo_rectangle_t);
cairo_rectangle_t c_rectangle(cairo_rectangle_t r) {
  r.x += 0.5; r.y -= 0.25; r.width += 1.0; r.height -= 2.0; return r;
}
cairo_rectangle_t apply_rectangle(RectangleFunction callback, cairo_rectangle_t r) {
  return callback(r);
}
int main(void) {
  cairo_surface_t *surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32,16,16);
  cairo_t *cr = cairo_create(surface);
  cairo_rectangle(cr,1.0,2.0,3.0,4.0);
  cairo_clip(cr);
  cairo_rectangle_list_t *list = cairo_copy_clip_rectangle_list(cr);
  int result = 10;
  if (list->status == CAIRO_STATUS_SUCCESS && list->num_rectangles == 1) {
    cairo_rectangle_t r = list->rectangles[0];
    cairo_rectangle_t a = haven_rectangle(r);
    cairo_rectangle_t b = haven_apply(c_rectangle,r);
    if (r.x == 1.0 && r.y == 2.0 && r.width == 3.0 && r.height == 4.0 &&
        a.x == 1.5 && a.y == 1.75 && a.width == 4.0 && a.height == 2.0 &&
        b.x == a.x && b.y == a.y && b.width == a.width && b.height == a.height)
      result = sut();
  }
  cairo_rectangle_list_destroy(list);
  cairo_destroy(cr);
  cairo_surface_destroy(surface);
  return result;
}
|}

let affine_header =
  {|
#include <CoreGraphics/CGAffineTransform.h>
typedef CGAffineTransform (*TransformFunction)(CGAffineTransform, signed char, unsigned char);
CGAffineTransform c_transform(CGAffineTransform t, signed char dx, unsigned char dy);
CGAffineTransform apply_transform(TransformFunction callback, CGAffineTransform t, signed char dx, unsigned char dy);
CGAffineTransform c_stack(int a,int b,int c,int d,int e,int f,int g,int h,CGAffineTransform t,signed char after);
int transform_tail(int marker, ...);
CGAffineTransform c_special(void);
int transform_bits(CGAffineTransform t);
|}

let affine_source =
  {|
cimport "api.h";
fn adjust_transform(CGAffineTransform t, i8 dx, u8 dy) -> CGAffineTransform {
  { t.a, t.b, t.c, t.d, t.tx + as<f64>(dx), t.ty + as<f64>(dy) }
}
pub fn haven_identity(CGAffineTransform t) -> CGAffineTransform { t }
pub fn haven_transform(CGAffineTransform t, i8 dx, u8 dy) -> CGAffineTransform {
  if dx < 0 { ret adjust_transform(t,dx,dy); };
  adjust_transform(t,dx,dy)
}
pub impure fn haven_apply(TransformFunction callback, CGAffineTransform t, i8 dx, u8 dy) -> CGAffineTransform {
  callback(t,dx,dy)
}
pub fn haven_stack(i32 a,i32 b,i32 c,i32 d,i32 e,i32 f,i32 g,i32 h,CGAffineTransform t,i8 after) -> CGAffineTransform {
  { t.a, t.b, t.c, t.d, t.tx + as<f64>(a+b+c+d+e+f+g+h), t.ty + as<f64>(after) }
}
type TransformOwner = struct { CGAffineTransform value; };
extend TransformOwner with {
  construct(CGAffineTransform t) { self->value = t; }
}
pub impure fn sut() -> i32 {
  let t = CGAffineTransformMake(2.0,0.0,0.0,3.0,10.0,-4.0);
  let CGPoint p = { 2.0, 3.0 };
  let q = CGPointApplyAffineTransform(p,t);
  if q.x != 14.0 || q.y != 5.0 { ret 1; };
  let inverse = CGAffineTransformInvert(t);
  let restored = CGPointApplyAffineTransform(q,inverse);
  if restored.x != p.x || restored.y != p.y { ret 2; };
  let a = c_transform(t,-5,251);
  if a.tx != 5.0 || a.ty != 247.0 || t.tx != 10.0 || t.ty != -4.0 { ret 3; };
  let b = apply_transform(haven_transform,t,-5,251);
  if b.tx != a.tx || b.ty != a.ty { ret 4; };
  let c = haven_apply(c_transform,t,-5,251);
  if c.tx != a.tx || c.ty != a.ty { ret 5; };
  let d = c_stack(1,2,3,4,5,6,7,8,t,-5);
  if d.tx != 46.0 || d.ty != -9.0 { ret 6; };
  if transform_tail(7,t,t,-5) != 0 { ret 7; };
  let owner = rc new! TransformOwner(t);
  if !CGAffineTransformEqualToTransform(owner->value,t) { ret 8; };
  let TransformFunction callback = haven_transform;
  let e = callback(t,5,251);
  if e.tx != 15.0 || e.ty != 247.0 { ret 9; };
  if transform_bits(haven_identity(c_special())) != 0 { ret 10; };
  0
}
|}

let affine_harness =
  {|
#include "api.h"
#include <stdarg.h>
#include <stdint.h>
#include <string.h>
_Static_assert(sizeof(CGAffineTransform) == 48 && _Alignof(CGAffineTransform) == 8,
               "CGAffineTransform layout");
extern int sut(void);
extern CGAffineTransform haven_identity(CGAffineTransform);
extern CGAffineTransform haven_transform(CGAffineTransform,signed char,unsigned char);
extern CGAffineTransform haven_apply(TransformFunction,CGAffineTransform,signed char,unsigned char);
extern CGAffineTransform haven_stack(int,int,int,int,int,int,int,int,CGAffineTransform,signed char);
CGAffineTransform c_transform(CGAffineTransform t,signed char dx,unsigned char dy) {
  t.tx += dx; t.ty += dy; return t;
}
CGAffineTransform apply_transform(TransformFunction callback,CGAffineTransform t,signed char dx,unsigned char dy) {
  return callback(t,dx,dy);
}
CGAffineTransform c_stack(int a,int b,int c,int d,int e,int f,int g,int h,CGAffineTransform t,signed char after) {
  t.tx += a+b+c+d+e+f+g+h; t.ty += after; return t;
}
int transform_tail(int marker, ...) {
  va_list args; va_start(args,marker);
  CGAffineTransform t=va_arg(args,CGAffineTransform), u=va_arg(args,CGAffineTransform);
  int after=va_arg(args,int); va_end(args);
  return marker != 7 || t.a != 2.0 || t.d != 3.0 || t.tx != 10.0 || t.ty != -4.0 ||
    memcmp(&t,&u,sizeof t) || after != -5;
}
CGAffineTransform c_special(void) {
  const uint64_t bits[6] = {UINT64_C(0x8000000000000000),UINT64_C(0x7ff8000012345678),
    UINT64_C(0x3ff0000000000000),UINT64_C(0xbff0000000000000),
    UINT64_C(0x7ff8000087654321),UINT64_C(0x8000000000000000)};
  CGAffineTransform t; memcpy(&t,bits,sizeof t); return t;
}
int transform_bits(CGAffineTransform t) {
  CGAffineTransform expected=c_special(); return memcmp(&t,&expected,sizeof t);
}
int main(void) {
  CGAffineTransform t=CGAffineTransformMake(2,0,0,3,10,-4);
  CGAffineTransform a=haven_transform(t,-5,251);
  if (a.tx != 5.0 || a.ty != 247.0 || t.tx != 10.0 || t.ty != -4.0) return 11;
  CGAffineTransform b=haven_apply(c_transform,t,-5,251);
  if (!CGAffineTransformEqualToTransform(a,b)) return 12;
  CGAffineTransform c=haven_stack(1,2,3,4,5,6,7,8,t,-5);
  if (c.tx != 46.0 || c.ty != -9.0) return 13;
  if (transform_bits(haven_identity(c_special()))) return 14;
  return sut();
}
|}

let run () =
  List.iter
    (fun target ->
      assert_true
        ("aggregate guard: " ^ target)
        (not (Haven.Ast.C_abi.supports_aggregates target)))
    [
      "aarch64-unknown-linux-gnu";
      "x86_64-apple-darwin";
      "x86_64-unknown-linux-gnu";
    ];
  let open Haven.Ast.C_abi in
  List.iter
    (fun target ->
      List.iter
        (fun fields ->
          assert_true
            ("aggregate plan target guard: " ^ target)
            (aggregate_plan target fields = None))
        [
          [ Integer 32; Integer 32 ];
          [ Integer 64; Integer 64 ];
          [ Double; Double ];
          [ Double; Double; Double; Double ];
          [ Double; Double; Double; Double; Double; Double ];
          [ Record [ Double; Double ]; Record [ Double; Double ] ];
        ])
    [ "aarch64-unknown-linux-gnu"; "x86_64-apple-darwin" ];
  List.iter
    (fun fields ->
      assert_true "unsupported aggregate shape"
        (aggregate_plan "arm64-apple-darwin" fields = None))
    [
      [ Integer 64 ];
      [ Integer 16; Integer 32 ];
      [ Integer 32; Integer 64 ];
      [ Integer 64; Integer 64; Integer 64 ];
      [ Other; Other ];
      [ Integer 32; Integer 32; Integer 32 ];
      [ Double ];
      [ Double; Integer 32 ];
      [ Double; Double; Double ];
      [ Double; Double; Double; Double; Double ];
      [ Double; Double; Double; Double; Double; Double; Double ];
      [ Double; Double; Double; Double; Double; Integer 64 ];
      [ Record [ Double; Double ] ];
      [ Record [ Integer 32; Integer 32 ]; Record [ Double; Double ] ];
    ];
  if Haven.Ast.C_abi.supports_aggregates (Llvm_target.Target.default_triple ())
  then (
    let ir =
      Test_llvm_ir.emit_ir
        {|
type Pair32 = struct { i32 x; u32 y; };
pub fn identity(Pair32 p) -> Pair32 { p }
|}
    in
    assert_true "Pair32 physical signature"
      (string_contains ir "define i64 @identity(i64");
    Test_ffi.run_native ~header ~name:"pair32" ~source ~harness ();
    let ir =
      Test_llvm_ir.emit_ir
        {|
type DoublePair = struct { f64 x; f64 y; };
pub fn identity(DoublePair p) -> DoublePair { p }
|}
    in
    assert_true "HFA asymmetric physical signature"
      (string_contains ir
         "define %haven.struct.DoublePair @identity([2 x double]");
    Test_ffi.run_native ~header:point_header ~name:"cgpoint"
      ~source:point_source ~harness:point_harness
      ~link_args:[ "-framework"; "CoreGraphics" ]
      ();
    let ir =
      Test_llvm_ir.emit_ir
        {|
type Pair = struct { f64 x; f64 y; };
type Nested = struct { Pair first; Pair second; };
pub fn identity(Nested value) -> Nested { value }
|}
    in
    assert_true "nested HFA physical signature"
      (string_contains ir "@identity([4 x double]");
    Test_ffi.run_native ~header:rect_header ~name:"cgrect" ~source:rect_source
      ~harness:rect_harness
      ~link_args:[ "-framework"; "CoreGraphics" ]
      ();
    let ir =
      Test_llvm_ir.emit_ir
        {|
type Int64Pair = struct { i64 location; u64 bits; };
pub fn identity(Int64Pair value) -> Int64Pair { value }
|}
    in
    assert_true "Int64Pair physical signature"
      (string_contains ir "define [2 x i64] @identity([2 x i64]");
    Test_ffi.run_native ~header:range_header ~name:"cfrange"
      ~source:range_source ~harness:range_harness
      ~link_args:[ "-framework"; "CoreFoundation" ]
      ();
    let ir =
      Test_llvm_ir.emit_ir
        {|
type Rectangle = struct { f64 x; f64 y; f64 width; f64 height; };
pub fn identity(Rectangle value) -> Rectangle { value }
|}
    in
    assert_true "four-double physical signature"
      (string_contains ir "@identity([4 x double]");
    let ir =
      Test_llvm_ir.emit_ir
        {|
type Transform = struct { f64 a; f64 b; f64 c; f64 d; f64 tx; f64 ty; };
pub fn identity(Transform value, i8 flag) -> Transform { value }
|}
    in
    assert_true "indirect result physical signature"
      (string_contains ir "define void @identity(ptr sret([6 x double]) align 8");
    assert_true "hidden result shifts narrow argument attributes"
      (string_contains ir ", ptr %1, i8 signext %2)");
    Test_ffi.run_native ~header:affine_header ~name:"cgaffinetransform"
      ~source:affine_source ~harness:affine_harness
      ~link_args:[ "-O2"; "-framework"; "CoreGraphics" ]
      ();
    let pkgconfig variable =
      try
        let result =
          Test_rc.run_command_capture ~prog:"pkg-config"
            ~args:[ "--variable=" ^ variable; "cairo" ]
        in
        match result.status with
        | Unix.WEXITED 0 -> Some (String.trim result.output)
        | _ -> None
      with Unix.Unix_error _ -> None
    in
    match (pkgconfig "includedir", pkgconfig "libdir") with
    | Some include_dir, Some lib_dir
      when Sys.file_exists (Filename.concat include_dir "cairo/cairo.h") ->
        Test_ffi.run_native ~header:(cairo_header include_dir) ~name:"cairo"
          ~source:cairo_source ~harness:cairo_harness
          ~link_args:[ "-I" ^ include_dir; "-L" ^ lib_dir; "-lcairo" ]
          ()
    | _ -> ())
