// SPDX-License-Identifier: GPL-2.0-or-later
// kdmode N: says whether virtual terminal N is in text or graphics mode.
#include <fcntl.h>
#include <linux/kd.h>
#include <stdio.h>
#include <sys/ioctl.h>

int main(int argc, char **argv) {
    char path[32];
    int mode = -1;
    snprintf(path, sizeof path, "/dev/tty%s", argc > 1 ? argv[1] : "1");
    int fd = open(path, O_RDWR | O_NOCTTY);
    if (fd < 0 || ioctl(fd, KDGETMODE, &mode) != 0) return 1;
    printf("KDMODE %s %s\n", argv[1], mode == KD_TEXT ? "text" : "graphics");
    return 0;
}
