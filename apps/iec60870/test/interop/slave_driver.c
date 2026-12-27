/* Minimal CS104 slave (controlled station) for iec60870_client_interop_SUITE,
 * built against lib60870-C (https://github.com/mz-automation/lib60870). Not
 * part of the iec60870 Erlang app -- a test fixture the suite compiles on
 * demand (iec60870_interop_lib.erl).
 *
 * usage: slave_driver <host> <port> <ip>[,<ip>...] [<ip>[,<ip>...] ...]
 *
 * Each address list is one redundancy group; peers in no group are refused.
 *
 * Commands on stdin, one per line:
 *   spont <ioa> <0|1>   enqueue a spontaneous M_SP_NA_1 for every group
 *   quit                stop (so does end of file, i.e. the suite is gone)
 *
 * Events on stdout, one per line:
 *   READY
 *   EVENT opened|closed|activated|deactivated <peer ip:port>
 *   QUEUED <ioa>
 *   GI <ca> <qoi>
 *   CLOCK <ca>
 *   CMD <ca> <ioa> <0|1> select|execute ok|rejected
 *   CI <ca> <qcc>
 *   PARAM <ca> <ioa> <value>
 *
 * Data at CA 1: IOA 100 = M_SP_NA_1 true, IOA 200 = M_ME_NC_1 3.5, IOA 300 =
 * M_IT_NA_1 42 (counter interrogation only). Single commands: IOA 100 accepts
 * select and execute, every other IOA is rejected with "unknown information
 * object address". Every P_ME_NC_1 is confirmed. The library itself answers
 * test commands.
 */

#include "cs104_slave.h"
#include "hal_thread.h"

#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CA 1

static CS104_Slave g_slave;

static void
connectionEventHandler(void* parameter, IMasterConnection con, CS104_PeerConnectionEvent event)
{
    (void) parameter;
    const char* name = "unknown";
    char peer[64] = "";

    switch (event) {
    case CS104_CON_EVENT_CONNECTION_OPENED: name = "opened"; break;
    case CS104_CON_EVENT_CONNECTION_CLOSED: name = "closed"; break;
    case CS104_CON_EVENT_ACTIVATED: name = "activated"; break;
    case CS104_CON_EVENT_DEACTIVATED: name = "deactivated"; break;
    }

    IMasterConnection_getPeerAddress(con, peer, sizeof(peer));
    printf("EVENT %s %s\n", name, peer);
}

static void
sendObject(IMasterConnection con, CS101_CauseOfTransmission cot, InformationObject io)
{
    CS101_ASDU asdu = CS101_ASDU_create(CS104_Slave_getAppLayerParameters(g_slave),
                                        false, cot, 0, CA, false, false);
    CS101_ASDU_addInformationObject(asdu, io);

    if (con)
        IMasterConnection_sendASDU(con, asdu);
    else
        CS104_Slave_enqueueASDU(g_slave, asdu);

    InformationObject_destroy(io);
    CS101_ASDU_destroy(asdu);
}

static bool
interrogationHandler(void* parameter, IMasterConnection con, CS101_ASDU asdu, uint8_t qoi)
{
    (void) parameter;
    bool ok = CS101_ASDU_getCA(asdu) == CA && qoi == IEC60870_QOI_STATION;

    printf("GI %d %d\n", CS101_ASDU_getCA(asdu), qoi);
    IMasterConnection_sendACT_CON(con, asdu, !ok);

    if (ok) {
        sendObject(con, CS101_COT_INTERROGATED_BY_STATION, (InformationObject)
                   SinglePointInformation_create(NULL, 100, true, IEC60870_QUALITY_GOOD));
        sendObject(con, CS101_COT_INTERROGATED_BY_STATION, (InformationObject)
                   MeasuredValueShort_create(NULL, 200, 3.5f, IEC60870_QUALITY_GOOD));
        IMasterConnection_sendACT_TERM(con, asdu);
    }

    return true;
}

static bool
counterHandler(void* parameter, IMasterConnection con, CS101_ASDU asdu, QualifierOfCIC qcc)
{
    (void) parameter;
    bool ok = CS101_ASDU_getCA(asdu) == CA;

    printf("CI %d %d\n", CS101_ASDU_getCA(asdu), qcc);
    IMasterConnection_sendACT_CON(con, asdu, !ok);

    if (ok) {
        struct sBinaryCounterReading bcr;
        BinaryCounterReading_create(&bcr, 42, 1, false, false, false);
        sendObject(con, CS101_COT_REQUESTED_BY_GENERAL_COUNTER, (InformationObject)
                   IntegratedTotals_create(NULL, 300, &bcr));
        IMasterConnection_sendACT_TERM(con, asdu);
    }

    return true;
}

static bool
readHandler(void* parameter, IMasterConnection con, CS101_ASDU asdu, int ioa)
{
    (void) parameter;

    if (CS101_ASDU_getCA(asdu) == CA && ioa == 200) {
        sendObject(con, CS101_COT_REQUEST, (InformationObject)
                   MeasuredValueShort_create(NULL, 200, 3.5f, IEC60870_QUALITY_GOOD));
    } else {
        CS101_ASDU_setCOT(asdu, CS101_COT_UNKNOWN_IOA);
        CS101_ASDU_setNegative(asdu, true);
        IMasterConnection_sendASDU(con, asdu);
    }

    return true;
}

static bool
clockSyncHandler(void* parameter, IMasterConnection con, CS101_ASDU asdu, CP56Time2a newTime)
{
    (void) parameter;
    (void) con;
    (void) newTime;
    printf("CLOCK %d\n", CS101_ASDU_getCA(asdu));
    return true;
}

static bool
asduHandler(void* parameter, IMasterConnection con, CS101_ASDU asdu)
{
    (void) parameter;

    if (CS101_ASDU_getTypeID(asdu) == P_ME_NC_1 &&
        CS101_ASDU_getCOT(asdu) == CS101_COT_ACTIVATION) {
        InformationObject par = CS101_ASDU_getElement(asdu, 0);
        if (par == NULL)
            return false;
        printf("PARAM %d %d %.1f\n", CS101_ASDU_getCA(asdu),
               InformationObject_getObjectAddress(par),
               ParameterFloatValue_getValue((ParameterFloatValue) par));
        InformationObject_destroy(par);
        IMasterConnection_sendACT_CON(con, asdu, false);
        return true;
    }

    if (CS101_ASDU_getTypeID(asdu) != C_SC_NA_1 ||
        CS101_ASDU_getCOT(asdu) != CS101_COT_ACTIVATION)
        return false;

    InformationObject io = CS101_ASDU_getElement(asdu, 0);
    if (io == NULL)
        return false;

    SingleCommand sc = (SingleCommand) io;
    int ioa = InformationObject_getObjectAddress(io);
    bool select = SingleCommand_isSelect(sc);
    bool ok = ioa == 100;

    printf("CMD %d %d %d %s %s\n", CS101_ASDU_getCA(asdu), ioa,
           SingleCommand_getState(sc) ? 1 : 0, select ? "select" : "execute",
           ok ? "ok" : "rejected");
    InformationObject_destroy(io);

    if (ok) {
        IMasterConnection_sendACT_CON(con, asdu, false);
        if (!select)
            IMasterConnection_sendACT_TERM(con, asdu);
    } else {
        CS101_ASDU_setCOT(asdu, CS101_COT_UNKNOWN_IOA);
        CS101_ASDU_setNegative(asdu, true);
        IMasterConnection_sendASDU(con, asdu);
    }

    return true;
}

static void
addGroup(const char* name, char* addresses)
{
    CS104_RedundancyGroup group = CS104_RedundancyGroup_create(name);
    char* ip;

    for (ip = strtok(addresses, ","); ip != NULL; ip = strtok(NULL, ","))
        CS104_RedundancyGroup_addAllowedClient(group, ip);

    CS104_Slave_addRedundancyGroup(g_slave, group);
}

int
main(int argc, char** argv)
{
    if (argc < 4) {
        fprintf(stderr, "usage: %s <host> <port> <ip,...> [<ip,...> ...]\n", argv[0]);
        return 2;
    }

    setvbuf(stdout, NULL, _IOLBF, 0);

    g_slave = CS104_Slave_create(100, 100);
    CS104_Slave_setLocalAddress(g_slave, argv[1]);
    CS104_Slave_setLocalPort(g_slave, atoi(argv[2]));
    CS104_Slave_setServerMode(g_slave, CS104_MODE_MULTIPLE_REDUNDANCY_GROUPS);

    int i;
    for (i = 3; i < argc; i++) {
        char name[16];
        snprintf(name, sizeof(name), "group-%d", i - 2);
        addGroup(name, argv[i]);
    }

    CS104_Slave_setConnectionEventHandler(g_slave, connectionEventHandler, NULL);
    CS104_Slave_setInterrogationHandler(g_slave, interrogationHandler, NULL);
    CS104_Slave_setCounterInterrogationHandler(g_slave, counterHandler, NULL);
    CS104_Slave_setReadHandler(g_slave, readHandler, NULL);
    CS104_Slave_setClockSyncHandler(g_slave, clockSyncHandler, NULL);
    CS104_Slave_setASDUHandler(g_slave, asduHandler, NULL);

    CS104_Slave_start(g_slave);
    if (!CS104_Slave_isRunning(g_slave)) {
        printf("FAILED could not listen on %s:%s\n", argv[1], argv[2]);
        CS104_Slave_destroy(g_slave);
        return 1;
    }
    printf("READY\n");

    char line[128];
    while (fgets(line, sizeof(line), stdin) != NULL) {
        int ioa, value;

        if (sscanf(line, "spont %d %d", &ioa, &value) == 2) {
            sendObject(NULL, CS101_COT_SPONTANEOUS, (InformationObject)
                       SinglePointInformation_create(NULL, ioa, value != 0,
                                                     IEC60870_QUALITY_GOOD));
            printf("QUEUED %d\n", ioa);
        } else if (strncmp(line, "quit", 4) == 0) {
            break;
        }
    }

    CS104_Slave_stop(g_slave);
    CS104_Slave_destroy(g_slave);
    return 0;
}
