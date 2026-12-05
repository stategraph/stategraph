/* Start a child process in a working directory of its own.

   The child calls only async-signal-safe functions between [fork] and [execve]: it allocates
   nothing, prints nothing, and never enters the OCaml runtime. Everything it reads is copied out of
   the OCaml heap before the fork. */

/* [caml_convert_signal_number] is the runtime's own mapping from an OCaml signal number to the
   system number, and the public headers keep it behind [CAML_INTERNALS]. */
#define CAML_INTERNALS

#include <caml/mlvalues.h>
#include <caml/memory.h>
#include <caml/alloc.h>
#include <caml/fail.h>
#include <caml/signals.h>
#include <caml/unixsupport.h>

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

/* The failure that the child reports to the parent. One [write] of this record is atomic, because
   its size is below [PIPE_BUF]. [operation] is the step that failed, and [argument] is the object
   it failed on, which the parent raises as the third argument of [Unix_error]. */
struct spawn_failure {
  int32_t error;
  char operation[16];
  char argument[32];
};

/* What the child needs. The strings point into one [malloc] block, so the child reads no OCaml
   heap after the fork. */
struct spawn_plan {
  const char *prog;
  char **argv;
  char **envp;
  const char *cwd; /* NULL when the child keeps the directory of this process */
  int fd[3];
  int mask_command;
  sigset_t mask;
  int report_fd;
};

/* The name of each of the three standard descriptors, for a failure that reports one. */
static const char *const std_names[3] = {"stdin", "stdout", "stderr"};

/* The name of the command that [mask_command] maps, for a failure that reports it. */
static const char *mask_command_argument(int code)
{
  switch (code) {
    case 0:
      return "SIG_BLOCK";
    case 1:
      return "SIG_UNBLOCK";
    default:
      return "SIG_SETMASK";
  }
}

/* No other [fork] of this stub may run between this [pipe] and this [fork], so a peer thread of
   this stub cannot [fork] into the interval where a report write end is not yet [FD_CLOEXEC]. A peer
   inside its own blocking section holds no runtime lock and can [fork] at any moment, so the runtime
   lock alone does not serialize a [fork].

   This lock serializes this stub against itself only. A binary that linked this stub together with
   another [fork]-capable site would break the invariant, and no lock can see that: today
   [Luv.Process.spawn] reaches binaries only through [abb] and [Unix.create_process] only through
   [hcl_ast], so no binary links both. The child inherits the lock held and never touches it: only
   the parent unlocks. */
static pthread_mutex_t spawn_fork_lock = PTHREAD_MUTEX_INITIALIZER;

/* Copy [error], [operation] and [argument] into [failure], cut to the width of each field. */
static void fill_failure(
    struct spawn_failure *failure, int error, const char *operation, const char *argument)
{
  size_t len;

  memset(failure, 0, sizeof(*failure));
  failure->error = error;
  len = strlen(operation);
  if (len >= sizeof(failure->operation)) len = sizeof(failure->operation) - 1;
  memcpy(failure->operation, operation, len);
  len = strlen(argument);
  if (len >= sizeof(failure->argument)) len = sizeof(failure->argument) - 1;
  memcpy(failure->argument, argument, len);
}

/* Report [error] of [operation] on [argument] to the parent and leave through [_exit], so that no
   handler of this process runs. Every signal is blocked: the dispositions are at their default
   action by now, and a signal must not kill the child before the record reaches the parent. */
static _Noreturn void child_report(
    int report_fd, int error, const char *operation, const char *argument)
{
  struct spawn_failure failure;
  sigset_t all;
  ssize_t written;

  fill_failure(&failure, error, operation, argument);

  sigfillset(&all);
  sigprocmask(SIG_SETMASK, &all, NULL);
  written = write(report_fd, &failure, sizeof(failure));
  (void)written;
  _exit(127);
}

/* [dup], but the copy is at least 3, so the swap below can close 0, 1 and 2 first. [name] is the
   descriptor that a failure reports. */
static int child_dup(int report_fd, int fd, const char *name)
{
  int copy = dup(fd);
  int inner;

  if (copy == -1) child_report(report_fd, errno, "dup", name);
  if (copy >= 3) return copy;
  inner = child_dup(report_fd, fd, name);
  close(copy);
  return inner;
}

/* The child: reset the dispositions, enter the directory, replace the three descriptors, apply the
   mask and run the program. No step returns. */
static _Noreturn void child_run(struct spawn_plan *plan)
{
  struct sigaction dfl;
  int temp[3];
  int i;

  /* This process may ignore a signal, or handle it with a function that reads a heap the child does
     not share. Every disposition goes back to [SIG_DFL]. [SIGKILL] and [SIGSTOP] have no default
     action and refuse the call, which is why a failure here is ignored. */
  memset(&dfl, 0, sizeof(dfl));
  dfl.sa_handler = SIG_DFL;
  sigemptyset(&dfl.sa_mask);
  for (i = 1; i < NSIG; i++) sigaction(i, &dfl, NULL);

  if (plan->cwd != NULL && chdir(plan->cwd) == -1)
    child_report(plan->report_fd, errno, "chdir", plan->cwd);

  /* Every copy exists before any target is replaced. This order keeps [~stdout:fd ~stderr:fd] with
     one [fd] correct. A close of a descriptor this process never opened fails and is ignored. */
  for (i = 0; i < 3; i++) temp[i] = child_dup(plan->report_fd, plan->fd[i], std_names[i]);
  for (i = 0; i < 3; i++) close(plan->fd[i]);
  for (i = 0; i < 3; i++) {
    if (dup2(temp[i], i) == -1) child_report(plan->report_fd, errno, "dup2", std_names[i]);
    close(temp[i]);
  }

  if (sigprocmask(plan->mask_command, &plan->mask, NULL) == -1)
    child_report(
        plan->report_fd, errno, "sigprocmask", mask_command_argument(plan->mask_command));

  execve(plan->prog, plan->argv, plan->envp);
  child_report(plan->report_fd, errno, "execve", plan->prog);
}

static mlsize_t environ_length(void)
{
  mlsize_t count = 0;

  while (environ[count] != NULL) count++;
  return count;
}

/* The bytes that [prog], every argument, the environment and the directory need, with one
   terminator each. */
static size_t strings_size(value v_prog, value v_argv, value v_env, mlsize_t envc, value v_cwd)
{
  size_t size = caml_string_length(v_prog) + 1;
  mlsize_t i;

  if (Is_block(v_cwd)) size += caml_string_length(Field(v_cwd, 0)) + 1;
  for (i = 0; i < Wosize_val(v_argv); i++)
    size += caml_string_length(Field(v_argv, i)) + 1;
  if (Is_block(v_env)) {
    for (i = 0; i < envc; i++)
      size += caml_string_length(Field(Field(v_env, 0), i)) + 1;
  } else {
    for (i = 0; i < envc; i++) size += strlen(environ[i]) + 1;
  }
  return size;
}

/* Copy the program, its arguments, the environment and the directory into one block, so that the
   child reads no OCaml heap. The two pointer arrays come first, so they start on an aligned
   address. The caller frees the block. */
static char *copy_plan(
    value v_prog, value v_argv, value v_env, value v_cwd, mlsize_t envc, struct spawn_plan *plan)
{
  mlsize_t argc = Wosize_val(v_argv);
  size_t strings = strings_size(v_prog, v_argv, v_env, envc, v_cwd);
  char *block = malloc(sizeof(char *) * (argc + envc + 2) + strings);
  char *cursor;
  char **argv;
  char **envp;
  size_t len;
  mlsize_t i;

  if (block == NULL) caml_raise_out_of_memory();
  argv = (char **)block;
  envp = argv + argc + 1;
  cursor = (char *)(envp + envc + 1);

  plan->prog = cursor;
  len = caml_string_length(v_prog) + 1;
  memcpy(cursor, String_val(v_prog), len);
  cursor += len;

  plan->cwd = NULL;
  if (Is_block(v_cwd)) {
    value v_dir = Field(v_cwd, 0);
    plan->cwd = cursor;
    len = caml_string_length(v_dir) + 1;
    memcpy(cursor, String_val(v_dir), len);
    cursor += len;
  }

  for (i = 0; i < argc; i++) {
    value v_arg = Field(v_argv, i);
    argv[i] = cursor;
    len = caml_string_length(v_arg) + 1;
    memcpy(cursor, String_val(v_arg), len);
    cursor += len;
  }
  argv[argc] = NULL;

  for (i = 0; i < envc; i++) {
    envp[i] = cursor;
    if (Is_block(v_env)) {
      value v_item = Field(Field(v_env, 0), i);
      len = caml_string_length(v_item) + 1;
      memcpy(cursor, String_val(v_item), len);
    } else {
      len = strlen(environ[i]) + 1;
      memcpy(cursor, environ[i], len);
    }
    cursor += len;
  }
  envp[envc] = NULL;

  plan->argv = argv;
  plan->envp = envp;
  return block;
}

/* The command the OCaml side encodes: 0 is [SIG_BLOCK], 1 is [SIG_UNBLOCK], 2 is [SIG_SETMASK]. */
static int mask_command(int code)
{
  switch (code) {
    case 0:
      return SIG_BLOCK;
    case 1:
      return SIG_UNBLOCK;
    default:
      return SIG_SETMASK;
  }
}

/* Read the failure record. Answer 0 when the [execve] happened, which the end of file reports: the
   close-on-exec write end died with it. Answer -1 when the pipe itself failed, and a short count
   when the record is incomplete. */
static ssize_t read_failure(int fd, struct spawn_failure *failure)
{
  char *cursor = (char *)failure;
  size_t left = sizeof(*failure);

  while (left > 0) {
    ssize_t got = read(fd, cursor, left);
    if (got == -1 && errno == EINTR) continue;
    if (got == -1) return -1;
    if (got == 0) break;
    cursor += got;
    left -= got;
  }
  return (ssize_t)(sizeof(*failure) - left);
}

CAMLprim value caml_abb_scheduler_select_launcher_spawn(
    value v_prog,
    value v_argv,
    value v_env,
    value v_cwd,
    value v_fds,
    value v_command,
    value v_signals,
    value v_unit)
{
  CAMLparam5(v_prog, v_argv, v_env, v_cwd, v_fds);
  CAMLxparam3(v_command, v_signals, v_unit);
  CAMLlocal1(v_arg);

  struct spawn_plan plan;
  struct spawn_failure failure;
  char *block;
  int report[2] = {-1, -1};
  int failed = 0;
  int status;
  ssize_t got = 0;
  pid_t pid = -1;
  mlsize_t envc;
  int i;

  memset(&failure, 0, sizeof(failure));
  envc = Is_block(v_env) ? Wosize_val(Field(v_env, 0)) : environ_length();
  block = copy_plan(v_prog, v_argv, v_env, v_cwd, envc, &plan);

  for (i = 0; i < 3; i++) plan.fd[i] = Int_val(Field(v_fds, i));
  plan.mask_command = mask_command(Int_val(v_command));
  sigemptyset(&plan.mask);
  for (i = 0; i < Wosize_val(v_signals); i++) {
    int signal = caml_convert_signal_number(Int_val(Field(v_signals, i)));
    if (signal > 0 && signal < NSIG) sigaddset(&plan.mask, signal);
  }

  /* The [read] of this pipe blocks, and so does the [waitpid] below, so the runtime lock is
     released for both. The child never leaves the section: it never returns to OCaml. */
  caml_enter_blocking_section();
  /* The lock is acquired inside the blocking section, where this thread holds no runtime lock, so
     no lock order can invert. */
  pthread_mutex_lock(&spawn_fork_lock);
  if (pipe(report) == -1) {
    failed = 1;
    fill_failure(&failure, errno, "pipe", "report");
  } else if (fcntl(report[0], F_SETFD, FD_CLOEXEC) == -1) {
    failed = 1;
    fill_failure(&failure, errno, "fcntl", "report[0]");
  } else if (fcntl(report[1], F_SETFD, FD_CLOEXEC) == -1) {
    failed = 1;
    fill_failure(&failure, errno, "fcntl", "report[1]");
  } else if ((pid = fork()) == -1) {
    failed = 1;
    fill_failure(&failure, errno, "fork", "");
  }

  if (failed) {
    /* No child exists, so the parent releases the lock. */
    pthread_mutex_unlock(&spawn_fork_lock);
  } else if (pid == 0) {
    /* The child runs no function that is not async-signal-safe between [fork] and [execve], so it
       never unlocks. It never returns to OCaml, so nobody observes the inherited lock. */
    close(report[0]);
    plan.report_fd = report[1];
    child_run(&plan);
  } else {
    pthread_mutex_unlock(&spawn_fork_lock);
    close(report[1]);
    report[1] = -1;
    got = read_failure(report[0], &failure);
    if (got != 0) {
      failed = 1;
      if (got != (ssize_t)sizeof(failure)) {
        fill_failure(&failure, got == -1 ? errno : EINVAL, "read", "report[0]");
      }
      /* The child wrote the record, or the pipe failed after it started, so it is there to reap. */
      while (waitpid(pid, &status, 0) == -1 && errno == EINTR) continue;
    }
  }
  if (report[0] != -1) close(report[0]);
  if (report[1] != -1) close(report[1]);
  caml_leave_blocking_section();

  free(block);

  if (failed) {
    /* The child names the operation and the object it failed on, so [Unix_error] reports both. */
    if (strcmp(failure.operation, "chdir") == 0 && Is_block(v_cwd)) {
      v_arg = Field(v_cwd, 0);
    } else if (strcmp(failure.operation, "execve") == 0) {
      v_arg = v_prog;
    } else {
      v_arg = caml_copy_string(failure.argument);
    }
    caml_unix_error(failure.error, failure.operation, v_arg);
  }
  CAMLreturn(Val_int(pid));
}

/* The interpreter passes the eight arguments of this stub in an array and the native code passes
   them in registers, so the two need one symbol each. */
CAMLprim value caml_abb_scheduler_select_launcher_spawn_bytecode(value *argv, int argn)
{
  (void)argn;
  return caml_abb_scheduler_select_launcher_spawn(
      argv[0], argv[1], argv[2], argv[3], argv[4], argv[5], argv[6], argv[7]);
}
