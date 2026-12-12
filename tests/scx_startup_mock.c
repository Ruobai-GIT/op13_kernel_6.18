/* SPDX-License-Identifier: GPL-2.0 */
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static volatile sig_atomic_t stopping;

static void on_signal(int signal_number)
{
	(void)signal_number;
	stopping = 1;
}

static int write_value(const char *path, const char *value)
{
	FILE *file = fopen(path, "w");
	if (!file)
		return 0;
	int ok = fprintf(file, "%s\n", value) > 0;
	return fclose(file) == 0 && ok;
}

int main(void)
{
	const char *sys = getenv("TEST_SCX_SYS");
	char state[4096], ops[4096];
	struct sigaction action = {0};
	struct timespec tick = { .tv_sec = 0, .tv_nsec = 100000000 };
	const char *fail_after_attach = getenv("TEST_SCX_FAIL_AFTER_ATTACH");
	int ticks = 0;
	int state_len, ops_len;

	if (!sys)
		return 2;
	state_len = snprintf(state, sizeof(state), "%s/state", sys);
	ops_len = snprintf(ops, sizeof(ops), "%s/root/ops", sys);
	if (state_len < 0 || (size_t)state_len >= sizeof(state) ||
	    ops_len < 0 || (size_t)ops_len >= sizeof(ops))
		return 2;
	action.sa_handler = on_signal;
	sigemptyset(&action.sa_mask);
	sigaction(SIGTERM, &action, NULL);
	sigaction(SIGINT, &action, NULL);
	if (!write_value(ops, "simple") || !write_value(state, "enabled"))
		return 3;
	while (!stopping) {
		nanosleep(&tick, NULL);
		if (fail_after_attach && *fail_after_attach && ++ticks >= 5)
			break;
	}
	write_value(state, "disabled");
	write_value(ops, "");
	return 0;
}
