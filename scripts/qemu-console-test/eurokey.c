// SPDX-License-Identifier: GPL-2.0-or-later
// Guest helper for scripts/qemu-console-test: put the euro sign on the backslash key, as a keymap
// with characters outside Latin-1 does.
#include <fcntl.h>
#include <linux/kd.h>
#include <linux/keyboard.h>
#include <sys/ioctl.h>

int main(void) {
    int fd = open("/dev/tty1", O_RDWR | O_NOCTTY);
    struct kbentry entry = {.kb_table = 0, .kb_index = 43, .kb_value = 0xF000 ^ 0x20AC};
    return fd < 0 || ioctl(fd, KDSKBENT, &entry) != 0;
}
