// Magnesium compiler - the back-end target interface.
//
// The back end is a target-independent core (back.c: driver and code-generation loop,
// opt.c: optimizations, regalloc.c: register allocation, code.c: code buffer, listing,
// line and unwind notes) plus one module per target architecture (x86_64.c, aarch64.c)
// that describes its registers and calling convention and turns allocated IR into machine
// code through its encoder (x64.c, ...). The core calls a target only through `T`.
// Contract: docs/internals.md, "Targets". Included by back-end files only.
#ifndef TARGET_H
#define TARGET_H

#include "magnesium.h"

#define TARGET_MAX_REGS 32 // physical registers per class, at most
// "Packed" register masks (uint64_t) hold both classes: GP registers in bits 0-31, FP registers
// in bits 32-63. Per-class masks are uint32_t with bit r for register r.
#define RMASK_FP_SHIFT 32
#define RBIT(r) (1u << (r))

// IR forms a target's instruction selection accepts; the core produces each one only when the
// target asks for it (opt.c).
enum {
    TF_SELECT = 1 << 0,       // OP_SELECT from if-conversion (integer and ordered float conditions)
    TF_SELECT_FEQ = 1 << 1,   // ... also with float == and != conditions
    TF_TEST_CC = 1 << 2,      // CC_TZ / CC_TNZ on OP_BR, OP_SETCC, OP_SELECT (form_tests)
    TF_LOAD_OPERAND = 1 << 3, // b_mem: a load folded into its user, and "[m] cc imm" compares (fold_loads)
    TF_RMW = 1 << 4,          // OP_RMW: read-modify-write of memory (form_rmw)
    TF_SWITCH = 1 << 5,       // OP_SWITCH: jump tables (form_switches)
};

typedef struct Target {
    const char *name; // as given to --arch

    // ---- register file and calling convention
    int nregs[2];                // registers per class, numbered 0 .. nregs-1
    uint32_t allocatable[2];     // may hold a vreg; the others of a class are the target's scratch registers
    uint32_t callee_saved[2];    // preserved across calls
    const int *gp_order;         // GP registers in the order the allocator tries them when no
    int ngp_order;               // preference decides (callee-saved ones first only when already in use)
    int ret_reg[2];              // the result register of a call, per class
    // Where each argument goes: a register (>= 0, of the vreg's class) or the k-th 8-byte stack
    // word (-1 - k). Returns the stack bytes used. Used for calls and for OP_ENTRY.
    int (*classify_args)(const int *args, int nargs, int *where);

    unsigned forms; // TF_* bits
    // Can gen_ins do this vector instruction (OP_V*: op, size, sign, cc)? NULL: no vector support,
    // the vectorizer (vectorize.c) leaves every loop alone.
    bool (*vec_ok)(const Ins *in);

    // ---- register-allocation constraints (regalloc.c calls these for every instruction)
    uint64_t (*clobbers)(Ins *in);        // packed mask of registers `in` destroys
    void (*ra_def)(Ins *in);              // extra constraints on the destination: ra_interfere, ra_forbid
    void (*ra_hints)(Ins *in, double wt); // preferences for the ops the core leaves to the target
                                          // (all but ENTRY, CALL, CALLI, RET, MOV, SELECT): ra_hint, ra_affinity

    // ---- code generation (back.c, per function, after register allocation)
    // Lay out the frame: F->slots[i].off, the callee-saved registers to save (used_regs: every
    // register the allocation used, per class), stack_arg_bytes of outgoing arguments, stack
    // alignment at calls (has_calls). Resets the target's per-function state. Returns whether
    // the function needs a frame at all.
    bool (*frame_layout)(const uint32_t used_regs[2]);
    void (*prologue)(void);              // set up the frame, with unwind notes
    void (*cfi_switch)(int framed);      // unwind notes only: the frame is (1) / is not (0) set up from here
    void (*gen_ins)(Ins *in, int next);  // one instruction; `next` is the block laid out next (-1: none);
                                         // OP_RET tears the frame down itself when in_frame
    bool (*gen_tail_call)(Ins *call);    // a call marked as tail call: jump instead; false = not possible
    void (*entry_stub)(bool want_sp);    // the program's entry code (docs/internals.md, "How a program starts")

    // ---- labels: owned by the encoder, since branch formats differ
    void (*reset_labels)(void);
    int (*new_label)(void);
    void (*bind_label)(int label);
    void (*align_code)(int boundary, int max_pad);
    void (*prune_labels)(size_t listing_from);
    int loop_align, loop_align_max_pad; // innermost loop heads start on this boundary (0: never)

    // ---- object files (exe.c, dwarf.c)
    // Patch code relocation r: `field` points at its bytes in the output, field_addr is their
    // address, target the address of r->sym or r->fn (r->addend not yet added).
    void (*apply_reloc)(uint8_t *field, const CodeReloc *r, int64_t field_addr, int64_t target);
    uint16_t elf_machine;
    uint32_t macho_cputype, macho_cpusubtype;
    bool macho_dyld;  // macOS executables are written by write_macho_dyld() (macho_dyld.c): loaded by
                      // dyld, position-independent, signed (arm64). Else: static, LC_UNIXTHREAD:
    uint32_t macho_thread_flavor, macho_thread_count; // LC_UNIXTHREAD state: flavor, size in 32-bit words
    int macho_pc_index;                               // which 64-bit word of that state is the pc
    int page_size[2];                                 // segment alignment, per OS_*
    int dwarf_sp, dwarf_ra;  // DWARF register numbers: stack pointer, return-address column
    int entry_cfa_offset;    // at a function's first instruction, CFA = sp + this
    bool ra_on_stack;        // ... and the return address is at CFA - 8 (else it is in dwarf_ra)
} Target;

extern const Target *T;
void write_macho_dyld(const char *path); // macho_dyld.c, for targets with macho_dyld
extern const Target target_x86_64, target_aarch64;
void target_select(void); // T from g_target_arch

// ---- code-generation state shared by the core and the target
extern Func *F;             // the function being compiled
extern int *block_label;    // the label of each block
extern bool in_frame;       // the code being emitted runs with the frame set up (shrink-wrapping)
extern int stack_arg_bytes; // outgoing stack-argument bytes, the maximum over all calls
extern bool has_calls;      // the function makes calls that are not tail calls

// ---- services for targets
// T->classify_args, also raising stack_arg_bytes to what the call needs
void classify_args(int *args, int nargs, int *where);
void cfi_note(int op, int dwarf_reg, int val);   // unwind note at the current code position
void add_table_ref(int sym, int off, int block); // data word sym+off = address of the block's code
int fconst_sym(double v, int size);              // a pooled read-only float constant (data symbol)
// register-allocation callbacks, only valid inside T->ra_def and T->ra_hints
void ra_hint(int v, int reg, double wt);  // vreg v would like register reg
void ra_affinity(int x, int y, double wt); // x and y would like the same register
void ra_interfere(int x, int y);           // x and y must not share a register
void ra_forbid(int v, uint64_t packed);    // v must not use these registers

// ---- code buffer and listing (code.c), shared by every encoder
extern bool g_listing; // build the listing in g_asm (`magnesium asm`)
void code_byte(int v);
int code_pos(void);
void asm_text(const char *fmt, ...) PRINTF(1, 2); // a raw listing line
const char *asm_fn_name(int fn);                   // names in the listing (prefixed with --strict-asm)
const char *asm_sym_name(int sym);
void note_line(const char *file, int line);        // the code from here on comes from file:line

// ---- inline assembly (asm.c): encode block ab, operand i in register opreg[i] (constants: ignored),
//      with listing lines and -g line rows; labels come from the target's label functions
void asm_emit(const AsmBlock *ab, const int *opreg);

// ---- IR helpers (opt.c)
bool opt_off(const char *name); // switched off with MAGNESIUM_NO
Ins mk_ins(int op);
int ins_uses(Ins *i, int **out);
int use_slots(Ins *i, int ***out);
int block_succs(Block *b, int **out);
bool is_pure(int op);
bool writes_memory(int op);
bool reads_memory(int op);
bool fits32(int64_t v);

#endif
