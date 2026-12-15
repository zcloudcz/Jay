/// No platform signals (a platform that is neither web nor dart:io).
void Function() startReconnectTriggers(void Function() onTrigger) => () {};
