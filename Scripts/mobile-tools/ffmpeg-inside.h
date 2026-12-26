// What ffmpeg's command line prints goes to the files it was given, and ending it doesn't end the app.
#ifndef SWIRL_FFMPEG_INSIDE_H
#define SWIRL_FFMPEG_INSIDE_H
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
extern FILE *swirl_out, *swirl_err;
_Noreturn void swirl_exit(int code);
int swirl_ffmpeg_main(int argc, char **argv);
void swirl_ffmpeg_stop(void);
#undef stdout
#undef stderr
#undef printf
#undef puts
#undef putchar
#undef exit
#define stdout swirl_out
#define stderr swirl_err
#define printf(...) fprintf(swirl_out, __VA_ARGS__)
#define puts(text) (fputs(text, swirl_out), fputc('\n', swirl_out))
#define putchar(c) fputc(c, swirl_out)
#define exit(code) swirl_exit(code)
#endif
