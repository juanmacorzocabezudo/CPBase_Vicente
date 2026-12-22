# ComidasPopulares.Base

## Correo de fluctuación de recetas

En el detalle de productos, el precio anterior es el coste unitario directo que
tenía el mejor proveedor de la misma lista antes del primer cambio pendiente de
verificación. El precio nuevo es el coste unitario directo del mejor proveedor
actual de esa lista. Si no había proveedor marcado, el precio anterior es cero.
El precio anterior se guarda al cambiar el proveedor marcado o su coste y se
descarta al verificar las líneas. Los cambios anteriores a la instalación de
esta funcionalidad no disponen de ese dato histórico.

El aviso agrupa los estados anterior y nuevo y resalta los cambios de proveedor
o marca en amarillo, incluso si el precio no cambia. El precio nuevo se muestra
en verde si es inferior al precio anterior y en rojo si es superior. El coste
estándar fijado se muestra en verde si es superior al precio nuevo, en rojo si
es inferior y en amarillo si son iguales. Si el precio nuevo es igual al
anterior, no se aplica color al precio nuevo.

En cada verificación, el aviso de precio de compra se envía una sola vez por
dirección y formato, aunque la dirección figure en varios grupos de destinatarios.

Para los destinatarios con «Incluir costes» desmarcado, los avisos de precios
solo se envían cuando cambia el proveedor o la marca y muestran únicamente
esos productos, sin importes. Tampoco reciben los correos de fluctuación de
coste estándar. Los correos de cambios de versión de receta se envían sin
importes únicamente cuando hay cambios de proveedor o marca. Las altas y bajas
de componentes con proveedor o marca también cuentan, incluida la primera
versión. Con la opción marcada, los envíos no cambian.

El correo de cambios de versión muestra el proveedor guardado en cada versión
junto a la marca y detecta los cambios de proveedor en los componentes.

La verificación de precios sincroniza los componentes de LM, pero no recalcula
los costes de las recetas ni incluye su tabla de fluctuaciones en ese aviso.
Los avisos indican desde qué pantalla o proceso se originó el cambio; cuando
no es posible identificar la pantalla, se indica expresamente.
