#include <IOKit/IOMessage.h>
static const unsigned int GuardCanSleep = kIOMessageCanSystemSleep;
static const unsigned int GuardWillSleep = kIOMessageSystemWillSleep;
static const unsigned int GuardHasPoweredOn = kIOMessageSystemHasPoweredOn;
