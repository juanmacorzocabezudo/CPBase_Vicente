codeunit 60002 "CP Price List Line Events"
{
    trigger OnRun()
    begin
    end;

    [EventSubscriber(ObjectType::Table, Database::"Price List Line", 'OnAfterVerify', '', false, false)]
    local procedure OnAfterVerify(var PriceListLine: Record "Price List Line")
    begin
        if PriceListLine."Best Vendor" then
            Message('Verificación completada. Se han actualizado los componentes de LM y las recetas afectadas.');
    end;
}
