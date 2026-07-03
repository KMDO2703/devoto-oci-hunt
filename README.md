# devoto-oci-hunt

Reintento automático en la nube (GitHub Actions) para crear la VM Always Free de Oracle
(`VM.Standard.A1.Flex`, 2 OCPU / 12 GB, `eu-frankfurt-1`) cuando aparezca capacidad ARM.

- El workflow `hunt` corre cada ~10 min, prueba los 3 Availability Domains de Frankfurt y,
  en cuanto uno tenga capacidad, crea la instancia.
- Es **idempotente**: si la instancia ya existe, no crea otra.
- Al conseguirla, abre un *issue* con la IP pública (GitHub te lo notifica por email) y
  **se auto-desactiva** para dejar de reintentar.

No contiene secretos en el código: la clave privada de la API de OCI vive como *secret*
cifrado del repositorio (`OCI_KEY`), nunca en los ficheros ni en los logs.

Cuando la VM esté creada, este repo se puede borrar sin consecuencias.
