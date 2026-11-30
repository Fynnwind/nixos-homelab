# Loopback ports of the Matrix stack, in one place so modules and tests agree.
{
  synapse = 8008;
  proxy = 8888; # tinyproxy: Synapse's only way out (push gateways)
  bridges = {
    telegram = 29317;
    whatsapp = 29318;
    signal = 29319;
  };
}
