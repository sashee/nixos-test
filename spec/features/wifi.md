## Wifi

* uses NetworkManager
* connects automatically to known networks
* power save is off
* uses randomized MAC
    * per SSID
    * the same network gets the same MAC every time
        * rare events can change it
* scans don't expose the permanent MAC
* DHCP identifiers (client ID, DUID, IAID, vendor class) are randomized per network or not sent
    * IAID can be 0 instead
    * hostname for DHCP is not sent
* global regulatory domain is set to HU
    * using a modprobe.d option
        * a test has to check that the setting is effective so that if the module becomes built-in there is early detection
