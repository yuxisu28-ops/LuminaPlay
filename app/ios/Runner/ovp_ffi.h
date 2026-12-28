#ifndef OVP_FFI_H
#define OVP_FFI_H

#include <stddef.h>

char *ovp_ping(void);
char *ovp_host_open(const char *data_dir);
char *ovp_host_dispatch(const char *action, const char *params_json);
void ovp_free_string(char *ptr);

#endif
