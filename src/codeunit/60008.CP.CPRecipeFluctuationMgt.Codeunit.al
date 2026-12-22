codeunit 60008 "CP Recipe Fluctuation Mgt"
{
    SingleInstance = true;

    // Codeunit para gestionar la detección de fluctuaciones de costes en recetas,
    // envío de notificaciones por email y fijación de costes estándar.

    procedure ProcessAllRecipes()
    var
        Item: Record Item;
        BOMComponent: Record "BOM Component";
        Setup: Record "CP Recipe Fluctuation Setup";
        ErrorItems: Text;
    begin
        Setup.GetSetup();
        SuppressEvents := true;
        ClearEmailBuffer();
        SetEmailTriggerSource(TriggerAllRecipesLbl);
        SetEmailTriggerLocation(ProcessAllRecipesLocationLbl);

        // Filtrar artículos no bloqueados
        Item.SetRange(Blocked, false);
        if Item.FindSet() then
            repeat
                // Solo procesar artículos que son recetas (tienen componentes LM)
                BOMComponent.SetRange("Parent Item No.", Item."No.");
                if not BOMComponent.IsEmpty() then
                    if not ProcessSingleRecipe(Item) then
                        ErrorItems += Item."No." + ', ';
            until Item.Next() = 0;

        // Actualizar fecha de última ejecución
        Setup.GetSetup();
        Setup."Last Run Date" := CurrentDateTime();
        Setup.Modify();

        // Enviar email con errores si hubo
        if ErrorItems <> '' then
            SendErrorNotification(ErrorItems);

        // Enviar email consolidado con todas las fluctuaciones
        FlushConsolidatedEmail();

        SuppressEvents := false;
    end;

    local procedure ProcessSingleRecipe(var Item: Record Item): Boolean
    var
        RecalcItem: Record Item;
        PreviousCost: Decimal;
        BOMCost: Decimal;
        CurrentEXWORK: Decimal;
    begin
        // Dedup: si este item ya se procesó en el batch actual, no volver a calcular ni
        // generar otra entrada de fluctuación. Evita duplicados cuando varios items de origen
        // comparten ancestros (p. ej. dos PI cuyo padre PT es el mismo).
        if ProcessedItemsInBatch.Contains(Item."No.") then
            exit(true);
        ProcessedItemsInBatch.Add(Item."No.");

        // Comparar contra el último coste registrado en fluctuaciones, no el actual del Item
        PreviousCost := GetLastRecordedCost(Item."No.");

        // Intentar recalcular coste estándar
        if not TryCalcItemCost(Item."No.") then begin
            CreateErrorEntry(Item, GetLastErrorText());
            exit(false);
        end;

        // Usar variable local para no alterar filtros del loop de ProcessAllRecipes
        RecalcItem.Get(Item."No.");

        // Calcular el EXWORK estándar real (BOM + costes adicionales) directamente desde componentes
        // y costes adicionales. Esto evita depender de que Alxia.CalcItem haya persistido Standard Cost,
        // cosa que no ocurre cuando la receta no tiene líneas de "Coste General" (BOM Aditional Cost).
        BOMCost := CalcBOMCostFromComponents(RecalcItem."No.");
        CurrentEXWORK := Round(BOMCost + CalcProductAdditionalCosts(RecalcItem."No.", BOMCost), 0.01);

        // Si Standard Cost no refleja el EXWORK real, persistirlo aquí
        if RecalcItem."Standard Cost" <> CurrentEXWORK then begin
            RecalcItem."Standard Cost" := CurrentEXWORK;
            RecalcItem.Modify();
        end;

        // Detectar si hay fluctuación respecto al último registro
        if RecalcItem."Standard Cost" <> PreviousCost then
            CreateFluctuationEntry(RecalcItem, PreviousCost);

        exit(true);
    end;

    [TryFunction]
    local procedure TryCalcItemCost(ItemNo: Code[20])
    var
        CalculateStdCost: Codeunit AlxiaCalculateStandardCost;
        AssemblyContainsProdBOM: Boolean;
    begin
        Clear(CalculateStdCost);
        // Pre-configurar parámetros para evitar diálogo StrMenu
        CalculateStdCost.GetCalcItemParameters(true, 2, AssemblyContainsProdBOM, false);
        CalculateStdCost.CalcItem(ItemNo, true);
    end;

    local procedure RecalcStandardCostOnly(ItemNo: Code[20]): Boolean
    var
        Item: Record Item;
        OldCost: Decimal;
        BOMCost: Decimal;
        NewCost: Decimal;
    begin
        // Recalcula y persiste únicamente el Standard Cost de un item, sin generar entrada
        // de fluctuación. Devuelve true si el coste cambió respecto a su valor anterior.
        // Se usa en el bucle iterativo de RecalcAndRecordAncestorFluctuations para estabilizar
        // costes antes de registrar las fluctuaciones (caso "diamante" en la cadena de LM).
        if not Item.Get(ItemNo) then
            exit(false);
        if Item.Blocked then
            exit(false);
        OldCost := Item."Standard Cost";
        if not TryCalcItemCost(ItemNo) then
            exit(false);
        if not Item.Get(ItemNo) then
            exit(false);
        BOMCost := CalcBOMCostFromComponents(ItemNo);
        NewCost := Round(BOMCost + CalcProductAdditionalCosts(ItemNo, BOMCost), 0.01);
        if Item."Standard Cost" <> NewCost then begin
            Item."Standard Cost" := NewCost;
            Item.Modify();
        end;
        exit(Item."Standard Cost" <> OldCost);
    end;

    local procedure RecalcAndRecordAncestorFluctuations(ComponentItemNo: Code[20])
    var
        Item: Record Item;
        AncestorList: List of [Code[20]];
        PreviousCosts: Dictionary of [Code[20], Decimal];
        ItemNo: Code[20];
        AnyChange: Boolean;
        Iteration: Integer;
        MaxIterations: Integer;
    begin
        // Recolecta todos los ancestros (recetas padre, abuelas, etc.) que dependen del componente
        // modificado. Recalcula sus costes estándar iterativamente hasta que ninguno cambia
        // (esto cubre topologías "diamante": un mismo padre que depende de varios hijos afectados).
        // Solo entonces registra UNA única entrada de fluctuación por item, comparando contra el
        // baseline previo. Evita así las entradas duplicadas con costes intermedios.
        GetAllParentRecipes(ComponentItemNo, AncestorList);
        if AncestorList.Count() = 0 then
            exit;

        // Snapshot del coste previo registrado para cada ancestro
        foreach ItemNo in AncestorList do
            if not PreviousCosts.ContainsKey(ItemNo) then
                PreviousCosts.Add(ItemNo, GetLastRecordedCost(ItemNo));

        // Bucle de estabilización. Cota de seguridad: profundidad máxima del subgrafo
        MaxIterations := AncestorList.Count() + 2;
        Iteration := 0;
        repeat
            AnyChange := false;
            Iteration += 1;
            foreach ItemNo in AncestorList do
                if RecalcStandardCostOnly(ItemNo) then
                    AnyChange := true;
        until (not AnyChange) or (Iteration >= MaxIterations);

        // Registrar a lo sumo UNA fluctuación por item, contra el baseline
        foreach ItemNo in AncestorList do
            if not ProcessedItemsInBatch.Contains(ItemNo) then
                if Item.Get(ItemNo) then
                    if not Item.Blocked then
                        if Item."Standard Cost" <> PreviousCosts.Get(ItemNo) then begin
                            ProcessedItemsInBatch.Add(ItemNo);
                            CreateFluctuationEntry(Item, PreviousCosts.Get(ItemNo));
                        end;
    end;

    local procedure CreateFluctuationEntry(var Item: Record Item; PreviousCost: Decimal)
    var
        Fluctuation: Record "CP Recipe Price Fluctuation";
        FluctuationAmount: Decimal;
        FluctuationPct: Decimal;
    begin
        FluctuationAmount := Item."Standard Cost" - PreviousCost;
        if PreviousCost <> 0 then
            FluctuationPct := (FluctuationAmount / PreviousCost) * 100
        else
            FluctuationPct := 100;

        Fluctuation.Init();
        Fluctuation."Item No." := Item."No.";
        Fluctuation."Previous Standard Cost" := PreviousCost;
        Fluctuation."Current Standard Cost" := Item."Standard Cost";
        Fluctuation."Fluctuation Amount" := FluctuationAmount;
        Fluctuation."Fluctuation %" := FluctuationPct;
        Fluctuation."Detection Date" := CurrentDateTime();
        Fluctuation."Item No. Series" := Item."No. Series";
        Fluctuation."Fluctuation Items" := CopyStr(GetFluctuatingComponents(Item."No."), 1, MaxStrLen(Fluctuation."Fluctuation Items"));
        Fluctuation."Change Source" := CurrentChangeSource;
        if not TryPopulateCostSnapshot(Fluctuation, Item) then;
        Fluctuation.Insert(true);

        // Auto-fijar la nueva entrada como "Receta fijada" para todos EXCEPTO los productos
        // cuyo "No." empieza por 'PT'. En esos, la receta fijada solo cambia cuando el usuario
        // lo hace manualmente desde la página.
        if CopyStr(Item."No.", 1, 2) <> 'PT' then
            AutoFixNewFluctuationEntry(Fluctuation);

        // Acumular para email consolidado (ya no se envía individual)
        AddToEmailBuffer(Fluctuation, Item);
    end;

    local procedure AutoFixNewFluctuationEntry(var NewFluctuation: Record "CP Recipe Price Fluctuation")
    var
        OtherEntry: Record "CP Recipe Price Fluctuation";
    begin
        // Desmarcar cualquier otra entrada fijada del mismo item
        OtherEntry.SetRange("Item No.", NewFluctuation."Item No.");
        OtherEntry.SetRange("Recipe Fixed", true);
        OtherEntry.SetFilter("Entry No.", '<>%1', NewFluctuation."Entry No.");
        if OtherEntry.FindSet() then
            repeat
                OtherEntry."Recipe Fixed" := false;
                Clear(OtherEntry."Fixed Date");
                Clear(OtherEntry."Fixed By");
                OtherEntry.Modify(false);
            until OtherEntry.Next() = 0;

        // Ejecutar la fijación completa (historial, costes adicionales, sub-ensamblados)
        FixRecipeCost(NewFluctuation."Item No.");

        // Marcar la nueva entrada como fijada
        NewFluctuation."Recipe Fixed" := true;
        NewFluctuation."Fixed Date" := CurrentDateTime();
        NewFluctuation."Fixed By" := CopyStr(UserId(), 1, MaxStrLen(NewFluctuation."Fixed By"));
        NewFluctuation.Modify(false);
    end;

    local procedure CreateErrorEntry(var Item: Record Item; ErrorText: Text)
    var
        Fluctuation: Record "CP Recipe Price Fluctuation";
    begin
        Fluctuation.Init();
        Fluctuation."Item No." := Item."No.";
        Fluctuation."Previous Standard Cost" := Item."Standard Cost";
        Fluctuation."Current Standard Cost" := Item."Standard Cost";
        Fluctuation."Fluctuation Amount" := 0;
        Fluctuation."Fluctuation %" := 0;
        Fluctuation."Detection Date" := CurrentDateTime();
        Fluctuation."Item No. Series" := Item."No. Series";
        Fluctuation."Has Error" := true;
        Fluctuation."Error Text" := CopyStr(ErrorText, 1, MaxStrLen(Fluctuation."Error Text"));
        if not TryPopulateCostSnapshot(Fluctuation, Item) then;
        Fluctuation.Insert(true);
    end;

    procedure GetFluctuatingComponents(ItemNo: Code[20]): Text
    var
        BOMComponent: Record "BOM Component";
        ComponentItem: Record Item;
        Result: Text;
    begin
        // Identificar componentes cuyo coste actual difiere del coste fijado en la receta
        BOMComponent.SetRange("Parent Item No.", ItemNo);
        BOMComponent.SetRange(Type, BOMComponent.Type::Item);
        BOMComponent.SetRange(Maquila, false);
        if BOMComponent.FindSet() then
            repeat
                if ComponentItem.Get(BOMComponent."No.") then
                    if ComponentItem."Unit Cost" <> ComponentItem."Standard Cost" then begin
                        if Result <> '' then
                            Result += ', ';
                        Result += ComponentItem."No." + ' (' + ComponentItem.Description + ')';
                    end;
            until BOMComponent.Next() = 0;

        exit(Result);
    end;

    local procedure AddToEmailBuffer(var Fluctuation: Record "CP Recipe Price Fluctuation"; var Item: Record Item)
    begin
        EmailBufferEntryNo += 1;
        TempEmailBuffer.Init();
        TempEmailBuffer.TransferFields(Fluctuation);
        TempEmailBuffer."Entry No." := EmailBufferEntryNo;
        TempEmailBuffer."Item No. Series" := Item."No. Series";
        TempEmailBuffer.Insert();
    end;

    procedure AddPriceChangeRecipe(ItemNo: Code[20]; VendorOrBrandChanged: Boolean)
    var
        Item: Record Item;
        Fluctuation: Record "CP Recipe Price Fluctuation";
    begin
        Item.Get(ItemNo);
        if Item.Blocked then
            exit;

        Fluctuation.Init();
        Fluctuation."Item No." := ItemNo;
        AddToEmailBuffer(Fluctuation, Item);
        if VendorOrBrandChanged then
            PriceChangeInfoRecipes.Add(ItemNo);
    end;

    procedure SetEmailTriggerSource(SourceDescription: Text)
    begin
        TriggerSourceDescription := SourceDescription;
    end;

    procedure SetEmailTriggerLocation(Location: Text)
    begin
        TriggerLocation := Location;
    end;

    procedure SetEmailTriggerCosts(PreviousCost: Decimal; CurrentCost: Decimal)
    begin
        TriggerItemPreviousCost := PreviousCost;
        TriggerItemCurrentCost := CurrentCost;
        HasTriggerCosts := true;
    end;

    procedure SetEmailTriggerDetails(DetailsHtml: Text)
    begin
        TriggerCostDetailsHtml := DetailsHtml;
    end;

    procedure AddPriceChangeItem(Item: Record Item; PreviousBestVendor: Record "CP Previous Best Vendor"; NewBestVendor: Record "Price List Line"; ItemType: Text)
    var
        PreviousRow: Text;
        NewRow: Text;
        VendorStyle: Text;
        BrandStyle: Text;
        PriceStyle: Text;
        StandardCostStyle: Text;
    begin
        PriceStyle := GetDifferenceStyle(NewBestVendor."Direct Unit Cost", PreviousBestVendor."Previous Price");
        StandardCostStyle := GetDifferenceStyle(NewBestVendor."Direct Unit Cost", Item."Standard Cost");
        if NewBestVendor."Direct Unit Cost" = Item."Standard Cost" then
            StandardCostStyle := ' style="background-color:#ffeb9c;color:#9c5700"';
        PriceStandardRows += '<tr><td>' + EncodeHtml(Item."No.") + '</td><td' + StandardCostStyle + '>' + Format(Item."Standard Cost") + '</td></tr>';

        if PreviousBestVendor."Previous Vendor No." <> NewBestVendor."Source No." then
            VendorStyle := ' style="background-color:#ffeb9c;color:#9c5700"';
        if PreviousBestVendor."Previous Variant Code" <> NewBestVendor."Variant Code" then
            BrandStyle := ' style="background-color:#ffeb9c;color:#9c5700"';
        PreviousRow := BuildPriceChangeRow(Item, GetVendorName(PreviousBestVendor."Previous Vendor No."), PreviousBestVendor."Previous Variant Code", ItemType, '', '');
        NewRow := BuildPriceChangeRow(Item, GetVendorName(NewBestVendor."Source No."), NewBestVendor."Variant Code", ItemType, VendorStyle, BrandStyle);
        PricePreviousRows += PreviousRow + '<td>' + Format(PreviousBestVendor."Previous Price") + '</td></tr>';
        PriceNewRows += NewRow + '<td' + PriceStyle + '>' + Format(NewBestVendor."Direct Unit Cost") + '</td></tr>';
        if (PreviousBestVendor."Previous Vendor No." <> NewBestVendor."Source No.") or
           (PreviousBestVendor."Previous Variant Code" <> NewBestVendor."Variant Code") then begin
            PricePreviousInfoRows += PreviousRow + '</tr>';
            PriceNewInfoRows += NewRow + '</tr>';
        end;
    end;

    local procedure GetDifferenceStyle(CurrentValue: Decimal; PreviousValue: Decimal): Text
    begin
        if CurrentValue > PreviousValue then
            exit(' style="background-color:#ffc7ce;color:#9c0006"');
        if CurrentValue < PreviousValue then
            exit(' style="background-color:#c6efce;color:#006100"');
        exit('');
    end;

    local procedure GetVendorName(VendorNo: Code[20]): Text
    var
        Vendor: Record Vendor;
    begin
        if VendorNo = '' then
            exit('-');
        if Vendor.Get(VendorNo) then
            exit(Vendor.Name);
        exit(StrSubstNo('Proveedor no encontrado (%1)', VendorNo));
    end;

    local procedure BuildPriceChangeRow(Item: Record Item; VendorName: Text; Brand: Code[20]; ItemType: Text; VendorStyle: Text; BrandStyle: Text): Text
    begin
        exit('<tr><td>' + EncodeHtml(Item."No.") + '</td><td>' + EncodeHtml(Item.Description) +
            '</td><td' + VendorStyle + '>' + EncodeHtml(VendorName) + '</td><td' + BrandStyle + '>' +
            EncodeHtml(Brand) + '</td><td>' + EncodeHtml(ItemType) + '</td>');
    end;

    local procedure BuildPriceChangeTableSection(Title: Text; Rows: Text; IncludePrice: Boolean; PriceTitle: Text): Text
    var
        ColumnCount: Integer;
        Result: Text;
    begin
        ColumnCount := 5;
        if IncludePrice then
            ColumnCount := 6;
        Result := StrSubstNo('<tr style="background-color:#255b90;color:#fff;"><th colspan="%1">%2</th></tr>', ColumnCount, EncodeHtml(Title));
        Result += '<tr style="background-color:#808080;color:#fff;"><th>Código</th><th>Descripción</th><th>Proveedor</th><th>Marca</th><th>Tipo</th>';
        if IncludePrice then
            Result += '<th>' + EncodeHtml(PriceTitle) + '</th>';
        exit(Result + '</tr>' + Rows);
    end;

    local procedure BuildPriceChangeTables(PreviousRows: Text; NewRows: Text; IncludePrice: Boolean): Text
    var
        ColumnCount: Integer;
        Result: Text;
    begin
        ColumnCount := 5;
        if IncludePrice then
            ColumnCount := 6;

        Result := '<table border="1" cellpadding="6" cellspacing="0" style="border-collapse:collapse;">';
        Result += BuildPriceChangeTableSection('ESTADO ANTERIOR', PreviousRows, IncludePrice, 'Precio anterior');
        Result += StrSubstNo('<tr><td colspan="%1" style="border:0;height:20px;padding:0;"></td></tr>', ColumnCount);
        Result += BuildPriceChangeTableSection('ESTADO NUEVO', NewRows, IncludePrice, 'Precio nuevo');
        exit(Result + '</table><br/>');
    end;

    local procedure BuildPriceChangeEmailDetails(IncludeCosts: Boolean): Text
    var
        Result: Text;
    begin
        if IncludeCosts then begin
            Result := '<table border="1" cellpadding="6" cellspacing="0" style="border-collapse:collapse;">';
            Result += '<tr style="background-color:#808080;color:#fff;"><th>Código</th><th>Coste estándar fijado</th></tr>' + PriceStandardRows + '</table><br/>';
            Result += BuildPriceChangeTables(PricePreviousRows, PriceNewRows, true);
        end else begin
            Result := BuildPriceChangeTables(PricePreviousInfoRows, PriceNewInfoRows, false);
        end;
        exit(Result);
    end;

    local procedure EncodeHtml(Value: Text): Text
    begin
        Value := Value.Replace('&', '&amp;');
        Value := Value.Replace('<', '&lt;');
        Value := Value.Replace('>', '&gt;');
        Value := Value.Replace('"', '&quot;');
        exit(Value.Replace('''', '&#39;'));
    end;

    procedure BuildItemPriceDetailsHeader(): Text
    var
        HeaderHtmlLbl: Label '<tr style="background-color:#333;color:#fff;"><th>%1</th><th>%2</th><th>%3</th><th>%4</th><th>%5</th><th>%6</th></tr>', Locked = true;
        CodeLbl: Label 'Código';
        DescriptionLbl: Label 'Descripción';
        BrandLbl: Label 'Marca';
        TypeLbl: Label 'Tipo';
        PreviousPriceLbl: Label 'Precio Anterior';
        NewPriceLbl: Label 'Precio Nuevo';
    begin
        exit(StrSubstNo(HeaderHtmlLbl, CodeLbl, DescriptionLbl, BrandLbl, TypeLbl, PreviousPriceLbl, NewPriceLbl));
    end;

    procedure ClearEmailBuffer()
    begin
        TempEmailBuffer.DeleteAll();
        EmailBufferEntryNo := 0;
        TriggerSourceDescription := '';
        TriggerLocation := '';
        TriggerItemPreviousCost := 0;
        TriggerItemCurrentCost := 0;
        HasTriggerCosts := false;
        TriggerCostDetailsHtml := '';
        PriceStandardRows := '';
        PricePreviousRows := '';
        PriceNewRows := '';
        PricePreviousInfoRows := '';
        PriceNewInfoRows := '';
        Clear(PriceChangeInfoRecipes);
        // Reiniciar el control de items ya procesados al iniciar un nuevo batch
        Clear(ProcessedItemsInBatch);
    end;

    procedure FlushConsolidatedEmail()
    begin
        FlushConsolidatedEmailInternal(false);
    end;

    procedure FlushPriceChangeEmail()
    begin
        if TempEmailBuffer.IsEmpty() then begin
            ClearEmailBuffer();
            exit;
        end;
        FlushConsolidatedEmailInternal(true);
    end;

    local procedure FlushConsolidatedEmailInternal(PriceChangeOnly: Boolean)
    var
        Item: Record Item;
        TempPTBuffer: Record "CP Recipe Price Fluctuation" temporary;
        TempCABuffer: Record "CP Recipe Price Fluctuation" temporary;
        TempOtherBuffer: Record "CP Recipe Price Fluctuation" temporary;
        SentCostRecipients: List of [Text];
        SentInfoRecipients: List of [Text];
        Subject: Text;
    begin
        if TempEmailBuffer.IsEmpty() then
            exit;

        // Classify entries by series into separate temp buffers
        if TempEmailBuffer.FindSet() then
            repeat
                TempEmailBuffer.TestField("Item No.");
                Item.Get(TempEmailBuffer."Item No.");
                if not Item.Blocked then
                    case TempEmailBuffer."Item No. Series" of
                        'M_PT':
                            begin
                                TempPTBuffer.TransferFields(TempEmailBuffer);
                                if TempPTBuffer.Insert() then;
                            end;
                        'M_CA':
                            begin
                                TempCABuffer.TransferFields(TempEmailBuffer);
                                if TempCABuffer.Insert() then;
                            end;
                        else
                            ClassifyByParentRecipes(TempEmailBuffer, TempPTBuffer, TempCABuffer, TempOtherBuffer);
                    end;
            until TempEmailBuffer.Next() = 0;

        Subject := ConsolidatedEmailSubjectLbl;
        if PriceChangeOnly then
            Subject := PriceChangeEmailSubjectLbl;

        // Send PT emails (with and without costs separately)
        if not TempPTBuffer.IsEmpty() then
            SendEmailsByRecipientType("Fluctuation Recipient Type"::PT, Subject, TempPTBuffer, PriceChangeOnly, SentCostRecipients, SentInfoRecipients);

        // Send CA emails
        if not TempCABuffer.IsEmpty() then
            SendEmailsByRecipientType("Fluctuation Recipient Type"::CA, Subject, TempCABuffer, PriceChangeOnly, SentCostRecipients, SentInfoRecipients);

        // Send Other (unrecognized series) to both groups
        if not TempOtherBuffer.IsEmpty() then begin
            SendEmailsByRecipientType("Fluctuation Recipient Type"::PT, Subject, TempOtherBuffer, PriceChangeOnly, SentCostRecipients, SentInfoRecipients);
            SendEmailsByRecipientType("Fluctuation Recipient Type"::CA, Subject, TempOtherBuffer, PriceChangeOnly, SentCostRecipients, SentInfoRecipients);
        end;

        ClearEmailBuffer();
    end;

    local procedure SendEmailsByRecipientType(RecipientType: Enum "Fluctuation Recipient Type"; Subject: Text; var TempBufferEntries: Record "CP Recipe Price Fluctuation" temporary; PriceChangeOnly: Boolean; var SentCostRecipients: List of [Text]; var SentInfoRecipients: List of [Text])
    var
        Recipient: Record "Fluctuation Recipient";
        CostRecipients: Text;
        InfoRecipients: Text;
        IncludeInfoRecipients: Boolean;
    begin
        Recipient.SetRange("Recipient Type", RecipientType);
        if not Recipient.FindSet() then
            exit;

        if PriceChangeOnly then
            IncludeInfoRecipients := HasPriceChangeInfoRecipe(TempBufferEntries);

        repeat
            if Recipient."Include Costs" then begin
                if not PriceChangeOnly then begin
                    if CostRecipients <> '' then
                        CostRecipients += ';';
                    CostRecipients += Recipient."Email Address";
                end else
                    AddUniquePriceRecipient(Recipient."Email Address", CostRecipients, SentCostRecipients);
            end else begin
                if IncludeInfoRecipients then
                    AddUniquePriceRecipient(Recipient."Email Address", InfoRecipients, SentInfoRecipients);
            end;
        until Recipient.Next() = 0;

        if CostRecipients <> '' then
            SendConsolidatedEmailForGroup(CostRecipients, Subject, TempBufferEntries, true, PriceChangeOnly);

        if InfoRecipients <> '' then
            SendConsolidatedEmailForGroup(InfoRecipients, Subject, TempBufferEntries, false, true);
    end;

    local procedure AddUniquePriceRecipient(EmailAddress: Text; var Recipients: Text; var SentRecipients: List of [Text])
    var
        NormalizedAddress: Text;
    begin
        NormalizedAddress := LowerCase(DelChr(EmailAddress, '<>', ' '));
        if SentRecipients.Contains(NormalizedAddress) then
            exit;
        SentRecipients.Add(NormalizedAddress);
        if Recipients <> '' then
            Recipients += ';';
        Recipients += EmailAddress;
    end;

    local procedure HasPriceChangeInfoRecipe(var TempBufferEntries: Record "CP Recipe Price Fluctuation" temporary): Boolean
    begin
        if TempBufferEntries.FindSet() then
            repeat
                if PriceChangeInfoRecipes.Contains(TempBufferEntries."Item No.") then
                    exit(true);
            until TempBufferEntries.Next() = 0;
        exit(false);
    end;

    local procedure SendConsolidatedEmailForGroup(Recipients: Text; Subject: Text; var TempBufferEntries: Record "CP Recipe Price Fluctuation" temporary; IncludeCosts: Boolean; PriceChangeOnly: Boolean)
    var
        Item: Record Item;
        User: Record User;
        Body: Text;
        ModifiedByName: Text[80];
        DisplayPreviousCost: Decimal;
        DisplayCurrentCost: Decimal;
        ModifiedByLbl: Label '<p><strong>Modificado por:</strong> %1</p>', Comment = '%1 = User full name';
        ModifiedFromLbl: Label '<p><strong>Modificado desde:</strong> %1</p>', Comment = '%1 = Location of the change';
    begin
        if PriceChangeOnly then
            Body := StrSubstNo('<h2>%1</h2>', PriceChangeEmailSubjectLbl)
        else
            Body := '<div style="font-family:Arial,sans-serif;"><h2>Fluctuación de coste detectada</h2>';

        ModifiedByName := CopyStr(UserId(), 1, MaxStrLen(ModifiedByName));
        User.SetRange("User Name", UserId());
        if User.FindFirst() then
            if User."Full Name" <> '' then
                ModifiedByName := User."Full Name";
        Body += StrSubstNo(ModifiedByLbl, ModifiedByName);

        if TriggerLocation <> '' then
            Body += StrSubstNo(ModifiedFromLbl, EncodeHtml(TriggerLocation))
        else
            Body += StrSubstNo(ModifiedFromLbl, UnknownLocationLbl);

        if TriggerSourceDescription <> '' then
            Body += StrSubstNo(EmailOriginLbl, TriggerSourceDescription);

        if IncludeCosts and HasTriggerCosts and not PriceChangeOnly then
            Body += StrSubstNo(EmailTriggerCostLbl, Format(TriggerItemPreviousCost), Format(TriggerItemCurrentCost));

        if IncludeCosts and (TriggerCostDetailsHtml <> '') and not PriceChangeOnly then
            Body += TriggerCostDetailsHtml;

        if PriceChangeOnly then begin
            Body += BuildPriceChangeEmailDetails(IncludeCosts);
        end else begin
            Body += '<br/>';
            Body += '<table border="1" cellpadding="6" cellspacing="0" style="border-collapse:collapse;font-family:Arial,sans-serif;">';
            Body += '<tr style="background-color:#333;color:#fff;">';
            if IncludeCosts then
                Body += '<th>Cod Prod</th><th>Descripción</th><th>Coste anterior</th><th>Coste nuevo</th><th>Fluctuación</th>'
            else
                Body += '<th>Cod Prod</th><th>Descripción</th>';
            Body += '</tr>';

            if TempBufferEntries.FindSet() then
                repeat
                    TempBufferEntries.TestField("Item No.");
                    Item.Get(TempBufferEntries."Item No.");

                    Body += '<tr>';
                    Body += StrSubstNo(EmailTdLbl, TempBufferEntries."Item No.");
                    Body += StrSubstNo(EmailTdLbl, Item.Description);
                    if IncludeCosts then begin
                        DisplayPreviousCost := Round(TempBufferEntries."Previous Standard Cost", 0.01);
                        DisplayCurrentCost := Round(TempBufferEntries."Current Standard Cost", 0.01);
                        Body += StrSubstNo(EmailTdLbl, Format(DisplayPreviousCost, 0, '<Precision,2:2><Standard Format,0>'));
                        Body += StrSubstNo(EmailTdLbl, Format(DisplayCurrentCost, 0, '<Precision,2:2><Standard Format,0>'));
                        Body += '<td>' + Format(DisplayCurrentCost - DisplayPreviousCost, 0, '<Precision,2:2><Standard Format,0>') + ' (' + Format(TempBufferEntries."Fluctuation %", 0, '<Precision,2:2><Standard Format,9>') + ' %)</td>';
                    end;
                    Body += '</tr>';
                until TempBufferEntries.Next() = 0;

            Body += '</table></div>';
        end;

        CreateAndSendEmail(Recipients, Subject, Body);
    end;

    local procedure SendErrorNotification(ErrorItems: Text)
    var
        Recipient: Record "Fluctuation Recipient";
        Recipients: Text;
        Subject: Text;
        Body: Text;
    begin
        Recipient.SetRange("Recipient Type", "Fluctuation Recipient Type"::Error);
        if Recipient.FindSet() then
            repeat
                if Recipients <> '' then
                    Recipients += ';';
                Recipients += Recipient."Email Address";
            until Recipient.Next() = 0;

        // Fallback: if no Error recipients, send to PT + CA recipients
        if Recipients = '' then
            Recipients := GetAllRecipientsForTypes();

        if Recipients = '' then
            exit;

        Subject := ErrorEmailSubjectLbl;
        Body := StrSubstNo(ErrorEmailBodyLbl, ErrorItems);

        CreateAndSendEmail(Recipients, Subject, Body);
    end;

    local procedure GetAllRecipientsForTypes(): Text
    var
        Recipient: Record "Fluctuation Recipient";
        Recipients: Text;
    begin
        Recipient.SetFilter("Recipient Type", '%1|%2', "Fluctuation Recipient Type"::PT, "Fluctuation Recipient Type"::CA);
        if Recipient.FindSet() then
            repeat
                if Recipients <> '' then
                    Recipients += ';';
                Recipients += Recipient."Email Address";
            until Recipient.Next() = 0;
        exit(Recipients);
    end;

    [TryFunction]
    local procedure TrySendEmail(Recipients: Text; Subject: Text; Body: Text)
    var
        FluctuationSetup: Record "CP Recipe Fluctuation Setup";
        TempEmailAccount: Record "Email Account";
        EmailMessage: Codeunit "Email Message";
        Email: Codeunit Email;
        RecipientList: List of [Text];
    begin
        RecipientList := Recipients.Split(';');
        EmailMessage.Create(RecipientList, Subject, Body, true);
        if FluctuationSetup.GetEmailAccount(TempEmailAccount) then
            Email.Send(EmailMessage, TempEmailAccount)
        else
            Email.Send(EmailMessage);
    end;

    local procedure CreateAndSendEmail(Recipients: Text; Subject: Text; Body: Text)
    begin
        if not TrySendEmail(Recipients, Subject, Body) then
            if not SuppressMessages then
                Message(EmailSendFailedMsg, GetLastErrorText());
    end;

    procedure FixRecipeCost(ItemNo: Code[20])
    var
        ItemLocal: Record Item;
        BOMAditionalCost: Record "BOM Aditional Cost";
        BOMComponent: Record "BOM Component";
        CostHistory: Record AGRALAHistoricoCosteGeneral;
        CalculateStdCost: Codeunit AlxiaCalculateStandardCost;
        AssemblyContainsProdBOM: Boolean;
    begin
        // 1. Recalcular coste estándar desde componentes LM
        Clear(CalculateStdCost);
        // Pre-configurar parámetros para evitar diálogo StrMenu
        CalculateStdCost.GetCalcItemParameters(true, 2, AssemblyContainsProdBOM, false);
        CalculateStdCost.CalcItem(ItemNo, true);

        // Recargar el artículo con el coste actualizado
        if not ItemLocal.Get(ItemNo) then
            exit;

        // 2. Registrar historial de coste estándar
        CostHistory.Reset();
        CostHistory.SetRange(AGRALAIdProducto, ItemNo);
        CostHistory.SetRange(AGRALACosteGeneral, ItemLocal."Standard Cost");
        if not CostHistory.FindFirst() then begin
            CostHistory.AGRALAIdProducto := ItemLocal."No.";
            CostHistory.AGRALACosteGeneral := ItemLocal."Standard Cost";
            CostHistory.AGRALAFechaModificacion := CurrentDateTime();
            CostHistory.Insert();
        end;

        // 3. Fijar costes adicionales del producto principal.
        //    Si NO hay líneas de Coste General, ActualicyCost no se llamaría y Standard Cost
        //    quedaría sin actualizar. En ese caso lo persistimos manualmente con el EXWORK real.
        BOMAditionalCost.Reset();
        BOMAditionalCost.SetRange("Item No", ItemNo);
        BOMAditionalCost.SetRange("BOM Version", 0);
        if BOMAditionalCost.FindFirst() then
            BOMAditionalCost.ActualicyCost(ItemNo, 0)
        else
            PersistStandardCostFromComponents(ItemNo);

        // 4. Fijar costes de sub-ensamblados
        BOMComponent.Reset();
        BOMComponent.SetRange("Parent Item No.", ItemNo);
        BOMComponent.SetRange(Maquila, false);
        BOMComponent.SetRange("Assembly BOM", true);
        if BOMComponent.FindSet() then
            repeat
                BOMAditionalCost.Reset();
                BOMAditionalCost.SetRange("Item No", BOMComponent."No.");
                if BOMAditionalCost.FindSet() then
                    repeat
                        BOMAditionalCost.ActualicyCost(BOMAditionalCost."Item No", BOMAditionalCost."BOM Version");
                    until BOMAditionalCost.Next() = 0;
            until BOMComponent.Next() = 0;

        // 5. Re-fijar costes del producto principal tras sub-ensamblados
        BOMAditionalCost.Reset();
        BOMAditionalCost.SetRange("Item No", ItemNo);
        BOMAditionalCost.SetRange("BOM Version", 0);
        if BOMAditionalCost.FindFirst() then
            BOMAditionalCost.ActualicyCost(ItemNo, 0)
        else
            PersistStandardCostFromComponents(ItemNo);
    end;

    local procedure PersistStandardCostFromComponents(ItemNo: Code[20])
    var
        ItemLocal: Record Item;
        BOMCost: Decimal;
        ExworkCost: Decimal;
    begin
        // Calcula el EXWORK estándar real (BOM + costes adicionales) y lo persiste en Item.
        // Necesario para recetas SIN líneas de "Coste General", donde ActualicyCost no se ejecuta.
        if not ItemLocal.Get(ItemNo) then
            exit;
        BOMCost := CalcBOMCostFromComponents(ItemNo);
        ExworkCost := Round(BOMCost + CalcProductAdditionalCosts(ItemNo, BOMCost), 0.01);
        if ItemLocal."Standard Cost" <> ExworkCost then begin
            ItemLocal."Standard Cost" := ExworkCost;
            ItemLocal.Modify();
        end;
    end;

    procedure CreateInitialEntries()
    var
        Item: Record Item;
        BOMComponent: Record "BOM Component";
        Fluctuation: Record "CP Recipe Price Fluctuation";
        ExistingFluctuation: Record "CP Recipe Price Fluctuation";
    begin
        // Crear entradas base para todas las recetas no bloqueadas que tienen componentes LM
        Item.SetRange(Blocked, false);
        if Item.FindSet() then
            repeat
                // Solo procesar artículos que son recetas (tienen componentes LM)
                BOMComponent.SetRange("Parent Item No.", Item."No.");
                if not BOMComponent.IsEmpty() then begin
                    // Solo crear si no existe ya una entrada para este artículo
                    ExistingFluctuation.SetRange("Item No.", Item."No.");
                    if ExistingFluctuation.IsEmpty() then begin
                        Fluctuation.Init();
                        Fluctuation."Entry No." := 0;
                        Fluctuation."Item No." := Item."No.";
                        Fluctuation."Previous Standard Cost" := Item."Standard Cost";
                        Fluctuation."Current Standard Cost" := Item."Standard Cost";
                        Fluctuation."Fluctuation Amount" := 0;
                        Fluctuation."Fluctuation %" := 0;
                        Fluctuation."Detection Date" := CurrentDateTime();
                        Fluctuation."Item No. Series" := Item."No. Series";
                        Fluctuation."Recipe Fixed" := true;
                        Fluctuation."Fixed Date" := CurrentDateTime();
                        Fluctuation."Fixed By" := CopyStr(UserId(), 1, MaxStrLen(Fluctuation."Fixed By"));
                        PopulateCostSnapshot(Fluctuation, Item);
                        Fluctuation.Insert(false);
                    end;
                end;
            until Item.Next() = 0;
    end;

    local procedure PopulateCostSnapshot(var Fluctuation: Record "CP Recipe Price Fluctuation"; var Item: Record Item)
    var
        BeneficioLine: Record "BOM Aditional Cost";
        TotalFixedCost: Decimal;
        TotalProductCosts: Decimal;
        BOMCost: Decimal;
        FixedProfitVal: Decimal;
        ProductProfitVal: Decimal;
    begin
        // Datos del artículo
        Fluctuation."Recipe Lot" := Item."Lote Receta";
        Fluctuation."Unit of Measure" := Item."Base Unit of Measure";
        Fluctuation."Statistics Lot" := Item."Statistics Lot";
        Fluctuation."Statistics Lot UoM" := CopyStr(Format(Item."Statistics Lot") + ' ' + Item."Base Unit of Measure", 1, MaxStrLen(Fluctuation."Statistics Lot UoM"));

        // ==== COSTES FIJADOS ====
        Fluctuation."Fixed BOM Total Cost" := Round(Item.Receta_CosteLMFijado, 0.01);
        TotalFixedCost := CalcFixedAdditionalCosts(Item."No.");

        // Separar beneficio fijado
        if FindBeneficioLine(BeneficioLine, Item."No.") then begin
            FixedProfitVal := BeneficioLine."Aditional fixed cost";
            Fluctuation."Fixed General Costs" := Round(TotalFixedCost - FixedProfitVal, 0.01);
            Fluctuation."Fixed Profit" := Round(FixedProfitVal, 0.01);
        end else begin
            Fluctuation."Fixed General Costs" := Round(TotalFixedCost, 0.01);
            Fluctuation."Fixed Profit" := 0;
        end;
        Fluctuation."Fixed EXWORK Standard" := Round(Item.Receta_CosteLMFijado + TotalFixedCost, 0.01);

        if (Fluctuation."Fixed General Costs" + Item.Receta_CosteLMFijado) <> 0 then
            Fluctuation."Fixed Profit %" := Round((FixedProfitVal / (Fluctuation."Fixed General Costs" + Item.Receta_CosteLMFijado) * 100), 0.01)
        else
            Fluctuation."Fixed Profit %" := 0;

        // ==== COSTES ACTUALES (PRODUCTO) ====
        BOMCost := CalcBOMCostFromComponents(Item."No.");
        Fluctuation."Current BOM Total Cost" := Round(BOMCost, 0.01);
        TotalProductCosts := CalcProductAdditionalCosts(Item."No.", BOMCost);

        // Separar beneficio producto
        if FindBeneficioLine(BeneficioLine, Item."No.") then begin
            ProductProfitVal := CalcBeneficioProductCost(BeneficioLine, Item."No.", BOMCost);
            Fluctuation."Current General Costs" := Round(TotalProductCosts - ProductProfitVal, 0.01);
            Fluctuation."Current Profit" := Round(ProductProfitVal, 0.01);
        end else begin
            Fluctuation."Current General Costs" := Round(TotalProductCosts, 0.01);
            Fluctuation."Current Profit" := 0;
        end;
        Fluctuation."Current EXWORK Standard" := Round(BOMCost + TotalProductCosts, 0.01);

        if (Fluctuation."Current General Costs" + BOMCost) <> 0 then
            Fluctuation."Current Profit %" := Round((ProductProfitVal / (Fluctuation."Current General Costs" + BOMCost) * 100), 0.01)
        else
            Fluctuation."Current Profit %" := 0;
    end;

    local procedure CalcBOMCostFromComponents(ItemNo: Code[20]): Decimal
    var
        BOMComp: Record "BOM Component";
        ComponentItem: Record Item;
        Resource: Record Resource;
        ItemUoM: Record "Item Unit of Measure";
        TotalCost: Decimal;
        UoMFactor: Decimal;
    begin
        BOMComp.SetRange("Parent Item No.", ItemNo);
        BOMComp.SetRange(Maquila, false);
        if BOMComp.FindSet() then
            repeat
                if BOMComp.Type = BOMComp.Type::Item then begin
                    if ComponentItem.Get(BOMComp."No.") then begin
                        if ItemUoM.Get(BOMComp."No.", BOMComp."Unit of Measure Code") then
                            UoMFactor := ItemUoM."Qty. per Unit of Measure"
                        else
                            UoMFactor := 1;
                        TotalCost += BOMComp."Quantity per" * ComponentItem."Standard Cost" * UoMFactor;
                    end;
                end else
                    if BOMComp.Type = BOMComp.Type::Resource then
                        if Resource.Get(BOMComp."No.") then
                            TotalCost += BOMComp."Quantity per" * Resource."Unit Cost";
            // Tipos desconocidos (Producto Estudio, Materia Prima Nueva, Supply) se omiten
            until BOMComp.Next() = 0;
        exit(TotalCost);
    end;

    local procedure CalcFixedAdditionalCosts(ItemNo: Code[20]): Decimal
    var
        BOMAditionalCost: Record "BOM Aditional Cost";
        TotalCost: Decimal;
    begin
        BOMAditionalCost.SetRange("Item No", ItemNo);
        BOMAditionalCost.SetRange("BOM Version", 0);
        if BOMAditionalCost.FindSet() then
            repeat
                TotalCost += BOMAditionalCost."Aditional fixed cost";
            until BOMAditionalCost.Next() = 0;
        exit(TotalCost);
    end;

    local procedure CalcProductAdditionalCosts(ItemNo: Code[20]; BOMCost: Decimal): Decimal
    var
        BOMAditionalCost: Record "BOM Aditional Cost";
        TotalCost: Decimal;
    begin
        // Fase 1: líneas sin "Apply on all cost"
        BOMAditionalCost.SetRange("Item No", ItemNo);
        BOMAditionalCost.SetRange("BOM Version", 0);
        BOMAditionalCost.SetRange("Apply on all cost", false);
        if BOMAditionalCost.FindSet() then
            repeat
                if BOMAditionalCost."Type Coste" = BOMAditionalCost."Type Coste"::"%" then
                    TotalCost += BOMCost * BOMAditionalCost.Value / 100
                else
                    TotalCost += BOMAditionalCost.Value;
            until BOMAditionalCost.Next() = 0;

        // Fase 2: líneas con "Apply on all cost" (típicamente el beneficio)
        BOMAditionalCost.SetRange("Apply on all cost", true);
        if BOMAditionalCost.FindSet() then
            repeat
                if BOMAditionalCost."Type Coste" = BOMAditionalCost."Type Coste"::"%" then
                    TotalCost += (TotalCost + BOMCost) * BOMAditionalCost.Value / 100
                else
                    TotalCost += BOMAditionalCost.Value;
            until BOMAditionalCost.Next() = 0;

        exit(TotalCost);
    end;

    local procedure CalcBeneficioProductCost(var BeneficioLine: Record "BOM Aditional Cost"; ItemNo: Code[20]; BOMCost: Decimal): Decimal
    var
        BOMAditionalCost: Record "BOM Aditional Cost";
        OtherLinesCost: Decimal;
    begin
        // Línea de beneficio sin "Apply on all" (caso fallback por descripción)
        if not BeneficioLine."Apply on all cost" then
            if BeneficioLine."Type Coste" = BeneficioLine."Type Coste"::"%" then
                exit(Round(BeneficioLine.Value * BOMCost / 100, 0.01))
            else
                exit(BeneficioLine.Value);

        // Calcular coste de todas las OTRAS líneas adicionales
        BOMAditionalCost.SetRange("Item No", ItemNo);
        BOMAditionalCost.SetRange("BOM Version", 0);
        BOMAditionalCost.SetFilter("No. Cost", '<>%1', BeneficioLine."No. Cost");
        if BOMAditionalCost.FindSet() then
            repeat
                if BOMAditionalCost."Type Coste" = BOMAditionalCost."Type Coste"::"%" then
                    OtherLinesCost += Round(BOMAditionalCost.Value * BOMCost / 100, 0.01)
                else
                    OtherLinesCost += BOMAditionalCost.Value;
            until BOMAditionalCost.Next() = 0;

        // Aplicar beneficio sobre (coste componentes + costes adicionales)
        if BeneficioLine."Type Coste" = BeneficioLine."Type Coste"::"%" then
            exit(Round(BeneficioLine.Value * (OtherLinesCost + BOMCost) / 100, 0.01))
        else
            exit(OtherLinesCost + BeneficioLine.Value);
    end;

    [TryFunction]
    local procedure TryPopulateCostSnapshot(var Fluctuation: Record "CP Recipe Price Fluctuation"; var Item: Record Item)
    begin
        PopulateCostSnapshot(Fluctuation, Item);
    end;

    local procedure FindBeneficioLine(var BeneficioLine: Record "BOM Aditional Cost"; ItemNo: Code[20]): Boolean
    begin
        // Primero: línea con "Apply on all cost" = TRUE
        BeneficioLine.Reset();
        BeneficioLine.SetRange("Item No", ItemNo);
        BeneficioLine.SetRange("BOM Version", 0);
        BeneficioLine.SetRange("Apply on all cost", true);
        if BeneficioLine.FindFirst() then
            exit(true);

        // Segundo: línea cuya descripción contenga 'beneficio'
        BeneficioLine.Reset();
        BeneficioLine.SetRange("Item No", ItemNo);
        BeneficioLine.SetRange("BOM Version", 0);
        if BeneficioLine.FindSet() then
            repeat
                if StrPos(LowerCase(BeneficioLine."Description Cost"), 'beneficio') > 0 then
                    exit(true);
            until BeneficioLine.Next() = 0;

        exit(false);
    end;

    local procedure GetLastRecordedCost(ItemNo: Code[20]): Decimal
    var
        LastEntry: Record "CP Recipe Price Fluctuation";
        Item: Record Item;
    begin
        LastEntry.SetRange("Item No.", ItemNo);
        LastEntry.SetRange("Has Error", false);
        LastEntry.SetCurrentKey("Item No.", "Detection Date");
        if LastEntry.FindLast() then
            exit(LastEntry."Current Standard Cost");

        // Si no hay entradas previas, usar el coste actual del Item como baseline
        if Item.Get(ItemNo) then
            exit(Item."Standard Cost");
        exit(0);
    end;

    procedure ProcessAndFixSingleRecipe(ItemNo: Code[20])
    var
        Item: Record Item;
        Fluctuation: Record "CP Recipe Price Fluctuation";
        PreviousCost: Decimal;
    begin
        if not Item.Get(ItemNo) then
            exit;

        // Dedup: si este item ya fue procesado en el batch actual (incluyendo propagaciones
        // desde otras llamadas), no repetir el cálculo ni generar otra fluctuación.
        if ProcessedItemsInBatch.Contains(ItemNo) then
            exit;
        ProcessedItemsInBatch.Add(ItemNo);

        PreviousCost := GetLastRecordedCost(ItemNo);

        SuppressEvents := true;
        FixRecipeCost(ItemNo);

        Item.Get(ItemNo);

        if Item."Standard Cost" <> PreviousCost then begin
            CreateFluctuationEntry(Item, PreviousCost);

            // Para productos cuyo "No." empieza por 'PT' NO se actualiza la "Receta fijada"
            // automáticamente. La fijación de receta solo cambia cuando el usuario lo hace
            // manualmente desde la página de fluctuaciones.
            if CopyStr(Item."No.", 1, 2) <> 'PT' then begin
                // Marcar la entrada como fijada (el usuario la fijó explícitamente)
                // First, uncheck all other fixed entries for this item
                Fluctuation.SetRange("Item No.", ItemNo);
                Fluctuation.SetRange("Recipe Fixed", true);
                if Fluctuation.FindSet() then
                    repeat
                        Fluctuation."Recipe Fixed" := false;
                        Clear(Fluctuation."Fixed Date");
                        Clear(Fluctuation."Fixed By");
                        Fluctuation.Modify(false);
                    until Fluctuation.Next() = 0;

                // Then, mark the new entry as fixed
                Fluctuation.Reset();
                Fluctuation.SetRange("Item No.", ItemNo);
                Fluctuation.SetRange("Has Error", false);
                Fluctuation.SetCurrentKey("Item No.", "Detection Date");
                if Fluctuation.FindLast() then begin
                    Fluctuation."Recipe Fixed" := true;
                    Fluctuation."Fixed Date" := CurrentDateTime();
                    Fluctuation."Fixed By" := CopyStr(UserId(), 1, MaxStrLen(Fluctuation."Fixed By"));
                    Fluctuation.Modify(false);
                end;
            end;

            // Propagar a recetas padre con el mismo flujo iterativo (estabilizar costes y
            // registrar a lo sumo una fluctuación por ancestro). Cubre topologías diamante.
            RecalcAndRecordAncestorFluctuations(ItemNo);
        end else begin
            Fluctuation.Init();
            Fluctuation."Item No." := Item."No.";
            Fluctuation."Previous Standard Cost" := PreviousCost;
            Fluctuation."Current Standard Cost" := Item."Standard Cost";
            AddToEmailBuffer(Fluctuation, Item);
        end;

        SuppressEvents := false;
    end;

    [EventSubscriber(ObjectType::Table, Database::Item, 'OnAfterModifyEvent', '', false, false)]
    local procedure OnItemCostChanged(var Rec: Record Item; var xRec: Record Item; RunTrigger: Boolean)
    begin
        if SuppressEvents then
            exit;
        if Rec."Standard Cost" = xRec."Standard Cost" then
            exit;

        SuppressEvents := true;
        ClearEmailBuffer();
        SetEmailTriggerLocation(ItemCostChangeLocationLbl);
        if not Rec.Blocked then begin
            SetEmailTriggerSource(StrSubstNo(TriggerItemCostChangedLbl, Rec."No.", Rec.Description));
            SetEmailTriggerCosts(xRec."Standard Cost", Rec."Standard Cost");
        end;

        // Mismo flujo iterativo que ProcessParentRecipes para evitar duplicados / costes intermedios.
        RecalcAndRecordAncestorFluctuations(Rec."No.");

        FlushConsolidatedEmail();
        SuppressEvents := false;
    end;

    [EventSubscriber(ObjectType::Table, Database::"BOM Component", 'OnAfterModifyEvent', '', false, false)]
    local procedure OnBOMComponentSubstitution(var Rec: Record "BOM Component"; var xRec: Record "BOM Component"; RunTrigger: Boolean)
    begin
        if SuppressEvents then
            exit;
        // Solo procesar sustituciones reales: ambos No. deben tener valor y ser distintos
        if (Rec."No." = xRec."No.") or (xRec."No." = '') or (Rec."No." = '') then
            exit;
        if Rec.Type <> Rec.Type::Item then
            exit;

        SuppressEvents := true;
        SuppressMessages := true;

        // Recalcular coste de la receta padre sin enviar email de fluctuación
        // (el email de cambios de versión ya se enviará cuando se certifique la receta)
        ProcessAndFixSingleRecipe(Rec."Parent Item No.");

        // NO enviar email de fluctuación aquí - solo cuando se cambia desde AlxModCosteEstandar
        ClearEmailBuffer();
        SuppressEvents := false;
        SuppressMessages := false;
    end;

    local procedure GetAllParentRecipes(ComponentNo: Code[20]; var RecipesToProcess: List of [Code[20]])
    var
        BOMComponent: Record "BOM Component";
    begin
        BOMComponent.SetRange(Type, BOMComponent.Type::Item);
        BOMComponent.SetRange("No.", ComponentNo);
        if BOMComponent.FindSet() then
            repeat
                if not RecipesToProcess.Contains(BOMComponent."Parent Item No.") then begin
                    RecipesToProcess.Add(BOMComponent."Parent Item No.");
                    // Buscar recursivamente hacia arriba en la cadena de LM
                    GetAllParentRecipes(BOMComponent."Parent Item No.", RecipesToProcess);
                end;
            until BOMComponent.Next() = 0;
    end;

    local procedure ClassifyByParentRecipes(var SourceEntry: Record "CP Recipe Price Fluctuation" temporary; var TempPTBuffer: Record "CP Recipe Price Fluctuation" temporary; var TempCABuffer: Record "CP Recipe Price Fluctuation" temporary; var TempOtherBuffer: Record "CP Recipe Price Fluctuation" temporary)
    var
        ParentItem: Record Item;
        ParentRecipes: List of [Code[20]];
        ParentItemNo: Code[20];
        AddedToPT: Boolean;
        AddedToCA: Boolean;
    begin
        // Buscar todas las recetas padre (recursivo) y clasificar según su serie
        GetAllParentRecipes(SourceEntry."Item No.", ParentRecipes);

        foreach ParentItemNo in ParentRecipes do
            if ParentItem.Get(ParentItemNo) then
                case ParentItem."No. Series" of
                    'M_PT':
                        AddedToPT := true;
                    'M_CA':
                        AddedToCA := true;
                end;

        if AddedToPT then begin
            TempPTBuffer.TransferFields(SourceEntry);
            if TempPTBuffer.Insert() then;
        end;

        if AddedToCA then begin
            TempCABuffer.TransferFields(SourceEntry);
            if TempCABuffer.Insert() then;
        end;

        // Si no tiene padres PT ni CA reconocidos, fallback al buffer "Other" (se envía a ambos)
        if (not AddedToPT) and (not AddedToCA) then begin
            TempOtherBuffer.TransferFields(SourceEntry);
            if TempOtherBuffer.Insert() then;
        end;
    end;

    procedure ProcessParentRecipes(ComponentItemNo: Code[20])
    var
        ComponentItem: Record Item;
        SavedPreviousCost: Decimal;
        SavedCurrentCost: Decimal;
        SavedHasTriggerCosts: Boolean;
        SavedLocation: Text;
    begin
        // Marcar que los cambios provienen de AlxModCosteEstandar
        CurrentChangeSource := CurrentChangeSource::AlxModCosteEstandar;

        SuppressMessages := true;
        // SuppressEvents evita que cada Item.Modify desencadene OnItemCostChanged y vuelva a iterar
        SuppressEvents := true;
        // Preservar los costes de disparo establecidos por el llamador (p.ej. página Modificar Coste Estándar),
        // ya que ClearEmailBuffer los resetea y son necesarios para mostrar el bloque
        // "Coste estándar anterior // Coste estándar actual" en el email consolidado.
        SavedPreviousCost := TriggerItemPreviousCost;
        SavedCurrentCost := TriggerItemCurrentCost;
        SavedHasTriggerCosts := HasTriggerCosts;
        SavedLocation := TriggerLocation;
        ClearEmailBuffer();
        SetEmailTriggerLocation(SavedLocation);
        if ComponentItem.Get(ComponentItemNo) then begin
            if not ComponentItem.Blocked then begin
                if SavedHasTriggerCosts then
                    SetEmailTriggerCosts(SavedPreviousCost, SavedCurrentCost);
                SetEmailTriggerSource(StrSubstNo(TriggerRawMaterialLbl, ComponentItemNo, ComponentItem.Description));
            end;
        end else
            Session.LogMessage('CP0004', 'Fluctuation email origin excluded because the item no longer exists.', Verbosity::Warning, DataClassification::SystemMetadata, TelemetryScope::ExtensionPublisher, 'Category', 'Recipe email');

        // Recalcula iterativamente hasta estabilizar y registra a lo sumo una fluctuación por item.
        // Esto evita duplicados tanto en cadenas lineales como en topologías "diamante".
        RecalcAndRecordAncestorFluctuations(ComponentItemNo);

        FlushConsolidatedEmail();
        SuppressEvents := false;
        SuppressMessages := false;

        // Limpiar el origen después de procesar
        Clear(CurrentChangeSource);
    end;

    procedure SetSuppressMessages(NewValue: Boolean)
    begin
        SuppressMessages := NewValue;
    end;

    procedure IsSuppressEvents(): Boolean
    begin
        exit(SuppressEvents);
    end;

    //JMC - 2026-06-22
    procedure CompareAndSendBOMVersionEmail(ItemNo: Code[20]; PreviousVersion: Integer; CurrentVersion: Integer)
    var
        Item: Record Item;
        User: Record User;
        FixedFluctuation: Record "CP Recipe Price Fluctuation";
        ComparisonFluctuation: Record "CP Recipe Price Fluctuation";
        CurrentHeader: Record 50024;
        CurrentBOMLines: Record 50025;
        EmailBody: Text;
        ComponentsTableHtml: Text;
        Recipients: Text;
        CostRecipients: Text;
        InfoRecipients: Text;
        Subject: Text;
        ModifiedByName: Text[80];
        ComparisonTitle: Text;
        ItemLineCode: Code[20];
        IsCatering: Boolean;
        UseCurrentSnapshot: Boolean;
        HasComparisonBaseline: Boolean;
        IncludeCosts: Boolean;
        RecipientGroup: Integer;
        SubjectLbl: Label 'Cambios en versión de receta - %1 (Receta fijada → v%2)', Comment = '%1=Item No, %2=Current Version';
        CateringSubjectLbl: Label 'Cambios en versión de receta - %1 (Versión anterior a la fijada → v%2)', Comment = '%1=Item No, %2=Current Version';
        ModifiedByLbl: Label '<p><strong>Modificado por:</strong> %1</p>', Comment = '%1 = User full name';
    begin
        // Obtener la versión actual archivada primero para saber el coste
        CurrentHeader.Reset();
        CurrentHeader.SetRange("Item No.", ItemNo);
        CurrentHeader.SetRange("BOM Version", CurrentVersion);
        if not CurrentHeader.FindFirst() then
            exit;

        // Obtener la entrada de fluctuación marcada como "Recipe Fixed"
        FixedFluctuation.Reset();
        FixedFluctuation.SetRange("Item No.", ItemNo);
        FixedFluctuation.SetRange("Recipe Fixed", true);
        if not FixedFluctuation.FindFirst() then
            exit; // No hay receta fijada para comparar

        if not Item.Get(ItemNo) then
            exit;
        if Item.Blocked then
            exit;

        ItemLineCode := GetItemLineCode(ItemNo);
        GetBOMVersionEmailRecipients(ItemLineCode, CostRecipients, InfoRecipients);
        if (CostRecipients = '') and (InfoRecipients = '') then
            exit;

        ComparisonFluctuation := FixedFluctuation;
        HasComparisonBaseline := true;
        IsCatering := ItemLineCode = 'CATERING';
        if IsCatering then begin
            ComparisonTitle := 'VERSIÓN ANTERIOR A LA FIJADA';
            UseCurrentSnapshot := true;
            HasComparisonBaseline := FindPreviousFluctuation(FixedFluctuation, ComparisonFluctuation);
        end else begin
            ComparisonTitle := 'RECETA FIJADA';
            UseCurrentSnapshot := false;
        end;

        ModifiedByName := CopyStr(UserId(), 1, MaxStrLen(ModifiedByName));
        User.SetRange("User Name", UserId());
        if User.FindFirst() then
            if User."Full Name" <> '' then
                ModifiedByName := User."Full Name";
        if IsCatering then
            Subject := StrSubstNo(CateringSubjectLbl, ItemNo, CurrentVersion)
        else
            Subject := StrSubstNo(SubjectLbl, ItemNo, CurrentVersion);

        for RecipientGroup := 1 to 2 do begin
            IncludeCosts := RecipientGroup = 1;
            if IncludeCosts then
                Recipients := CostRecipients
            else
                Recipients := InfoRecipients;

            if Recipients <> '' then begin
                ComponentsTableHtml := '';
                if PreviousVersion = 0 then begin
                    if IncludeCosts or HasVersionVendorOrBrand(ItemNo, CurrentVersion) then
                        ComponentsTableHtml := BuildCurrentVersionComponentsTable(ItemNo, CurrentVersion, IncludeCosts);
                end else
                    ComponentsTableHtml := BuildComponentsComparisonTables(ItemNo, PreviousVersion, CurrentVersion, IncludeCosts);

                if IncludeCosts or (ComponentsTableHtml <> '') then begin
                    EmailBody := '<html><body>';
                    EmailBody += '<h2>Cambios en versión de receta certificada</h2>';
                    EmailBody += '<p><strong>Producto:</strong> ' + ItemNo + ' - ' + Item.Description + '</p>';
                    EmailBody += StrSubstNo(ModifiedByLbl, ModifiedByName);
                    EmailBody += '<br/>';
                    EmailBody += BuildRecipeComparisonTable(CurrentHeader, ComparisonFluctuation, ComparisonTitle, UseCurrentSnapshot, HasComparisonBaseline, IncludeCosts);

                    if PreviousVersion = 0 then begin
                        EmailBody += '<br/><br/>';
                        EmailBody += '<h3 style="background-color:#000000;color:#ffffff;padding:10px;">COMPONENTES ACTUALES</h3>';
                        EmailBody += '<p>No existe una versión archivada anterior para comparar los componentes.</p>';
                        if ComponentsTableHtml <> '' then
                            EmailBody += ComponentsTableHtml
                        else
                            EmailBody += '<p>Sin componentes actuales disponibles para mostrar.</p>';
                    end else
                        if ComponentsTableHtml <> '' then begin
                            EmailBody += '<br/><br/>';
                            EmailBody += '<h3 style="background-color:#000000;color:#ffffff;padding:10px;">COMPONENTES CON CAMBIOS</h3>';
                            EmailBody += ComponentsTableHtml;
                        end;

                    EmailBody += '</body></html>';
                    SendBOMVersionEmail(Recipients, Subject, EmailBody);
                end;
            end;
        end;
    end;

    local procedure HasVersionVendorOrBrand(ItemNo: Code[20]; VersionNo: Integer): Boolean
    var
        VersionLine: Record 50025;
    begin
        VersionLine.SetRange("Parent Item No.", ItemNo);
        VersionLine.SetRange("BOM Version", VersionNo);
        VersionLine.SetRange(Type, VersionLine.Type::Item);
        VersionLine.SetRange(Maquila, false);
        if VersionLine.FindSet() then
            repeat
                if (VersionLine."Proveedor por Defecto" <> '') or (VersionLine."Variant Code" <> '') then
                    if IsUnblockedEmailComponent(VersionLine."No.") then
                        exit(true);
            until VersionLine.Next() = 0;
        exit(false);
    end;

    local procedure GetItemLineCode(ItemNo: Code[20]): Code[20]
    var
        DefaultDimension: Record "Default Dimension";
    begin
        if not DefaultDimension.Get(Database::Item, ItemNo, 'LINEA') then
            exit('');

        exit(UpperCase(DefaultDimension."Dimension Value Code"));
    end;

    local procedure FindPreviousFluctuation(FixedFluctuation: Record "CP Recipe Price Fluctuation"; var PreviousFluctuation: Record "CP Recipe Price Fluctuation"): Boolean
    begin
        PreviousFluctuation.Reset();
        PreviousFluctuation.SetRange("Item No.", FixedFluctuation."Item No.");
        PreviousFluctuation.SetRange("Has Error", false);
        PreviousFluctuation.SetCurrentKey("Item No.", "Detection Date");

        PreviousFluctuation.SetRange("Detection Date", FixedFluctuation."Detection Date");
        PreviousFluctuation.SetFilter("Entry No.", '<%1', FixedFluctuation."Entry No.");
        if PreviousFluctuation.FindLast() then
            exit(true);

        PreviousFluctuation.Reset();
        PreviousFluctuation.SetRange("Item No.", FixedFluctuation."Item No.");
        PreviousFluctuation.SetRange("Has Error", false);
        PreviousFluctuation.SetCurrentKey("Item No.", "Detection Date");
        PreviousFluctuation.SetFilter("Detection Date", '<%1', FixedFluctuation."Detection Date");
        exit(PreviousFluctuation.FindLast());
    end;

    local procedure BuildRecipeComparisonTable(CurrentHeader: Record 50024; ComparisonFluctuation: Record "CP Recipe Price Fluctuation"; ComparisonTitle: Text; UseCurrentSnapshot: Boolean; HasComparisonBaseline: Boolean; IncludeCosts: Boolean): Text
    var
        TableHtml: Text;
        DetectionDateLabel: Text;
        DetectionDateText: Text;
        BOMCostLabel: Text;
        BOMTotalCost: Decimal;
        GeneralCosts: Decimal;
        EXWORKStandard: Decimal;
        HeaderCellLbl: Label '<td colspan="2" style="background-color:#000000;color:#ffffff;font-weight:bold;font-size:1.17em;padding:10px;">%1</td>', Locked = true;
    begin
        if UseCurrentSnapshot then begin
            DetectionDateLabel := 'Fecha Detección';
            DetectionDateText := Format(ComparisonFluctuation."Detection Date", 0, '<Day,2>/<Month,2>/<Year4> <Hours24,2>:<Minutes,2>');
            BOMCostLabel := 'Coste LM';
            BOMTotalCost := ComparisonFluctuation."Current BOM Total Cost";
            GeneralCosts := ComparisonFluctuation."Current General Costs";
            EXWORKStandard := ComparisonFluctuation."Current EXWORK Standard";
        end else begin
            DetectionDateLabel := 'Fecha Fijación';
            DetectionDateText := Format(ComparisonFluctuation."Fixed Date", 0, '<Day,2>/<Month,2>/<Year4> <Hours24,2>:<Minutes,2>');
            BOMCostLabel := 'Coste LM Fijado';
            BOMTotalCost := ComparisonFluctuation."Fixed BOM Total Cost";
            GeneralCosts := ComparisonFluctuation."Fixed General Costs";
            EXWORKStandard := ComparisonFluctuation."Fixed EXWORK Standard";
        end;

        TableHtml := '<table width="100%" border="0" cellpadding="0" cellspacing="0" style="border-collapse:collapse;">';
        TableHtml += '<tr>' + StrSubstNo(HeaderCellLbl, ComparisonTitle) + '<td width="4%"></td>';
        TableHtml += StrSubstNo(HeaderCellLbl, 'VERSIÓN ACTUAL (' + Format(CurrentHeader."BOM Version") + ')') + '</tr>';
        TableHtml += '<tr><td colspan="5" height="10"></td></tr>';

        TableHtml += BuildRecipeComparisonRow(DetectionDateLabel, DetectionDateText, 'Fecha Versión', Format(CurrentHeader."Version Date"), '', HasComparisonBaseline, true, IncludeCosts);
        TableHtml += BuildRecipeComparisonRow('Lote Receta', Format(ComparisonFluctuation."Recipe Lot"), 'Lote Receta', Format(CurrentHeader."Lote Receta"),
            GetNumericChangeColor(CurrentHeader."Lote Receta", ComparisonFluctuation."Recipe Lot", HasComparisonBaseline), HasComparisonBaseline, false, IncludeCosts);
        TableHtml += BuildRecipeComparisonRow('Unidad Base', ComparisonFluctuation."Unit of Measure", 'Unidad Base', CurrentHeader."Base Unit of Measure", '', HasComparisonBaseline, false, IncludeCosts);
        if IncludeCosts then begin
            TableHtml += BuildRecipeComparisonRow(BOMCostLabel, Format(Round(BOMTotalCost, 0.01), 0, '<Precision,2:2><Standard Format,0>') + ' €',
                'Coste LM Fijado', Format(Round(CurrentHeader.CosteLMFijado, 0.01), 0, '<Precision,2:2><Standard Format,0>') + ' €',
                GetNumericChangeColor(Round(CurrentHeader.CosteLMFijado, 0.01), Round(BOMTotalCost, 0.01), HasComparisonBaseline), HasComparisonBaseline, false, IncludeCosts);
            TableHtml += BuildRecipeComparisonRow('Costes Generales', Format(Round(GeneralCosts, 0.01), 0, '<Precision,2:2><Standard Format,0>') + ' €',
                'Costes Generales', Format(Round(CurrentHeader.CostesGenerales, 0.01), 0, '<Precision,2:2><Standard Format,0>') + ' €',
                GetNumericChangeColor(Round(CurrentHeader.CostesGenerales, 0.01), Round(GeneralCosts, 0.01), HasComparisonBaseline), HasComparisonBaseline, false, IncludeCosts);
            TableHtml += BuildRecipeComparisonRow('ExWork', Format(Round(EXWORKStandard, 0.01), 0, '<Precision,2:2><Standard Format,0>') + ' €',
                'ExWork', Format(Round(CurrentHeader.ExWork, 0.01), 0, '<Precision,2:2><Standard Format,0>') + ' €',
                GetNumericChangeColor(Round(CurrentHeader.ExWork, 0.01), Round(EXWORKStandard, 0.01), HasComparisonBaseline), HasComparisonBaseline, false, IncludeCosts);
        end;

        TableHtml += '</table>';
        exit(TableHtml);
    end;

    local procedure BuildRecipeComparisonRow(LeftName: Text; LeftValue: Text; RightName: Text; RightValue: Text; RightColor: Text; HasComparisonBaseline: Boolean; IsFirstRow: Boolean; IncludeCosts: Boolean): Text
    var
        RowHtml: Text;
        NameCellLbl: Label '<td width="24%2" style="border:1px solid #888888;font-weight:bold;padding:8px;background-color:#f0f0f0;">%1</td>', Locked = true;
        ValueCellLbl: Label '<td width="24%3" style="border:1px solid #888888;padding:8px;%1">%2</td>', Locked = true;
    begin
        RowHtml := '<tr>';
        if HasComparisonBaseline then begin
            RowHtml += StrSubstNo(NameCellLbl, LeftName, '%');
            RowHtml += StrSubstNo(ValueCellLbl, '', LeftValue, '%');
        end else
            if IsFirstRow then
                if IncludeCosts then
                    RowHtml += '<td colspan="2" rowspan="6" valign="top" style="padding:8px;">No existe una detección anterior a la receta fijada para realizar la comparación.</td>'
                else
                    RowHtml += '<td colspan="2" rowspan="3" valign="top" style="padding:8px;">No existe una detección anterior a la receta fijada para realizar la comparación.</td>';

        RowHtml += '<td width="4%"></td>';
        RowHtml += StrSubstNo(NameCellLbl, RightName, '%');
        RowHtml += StrSubstNo(ValueCellLbl, RightColor, RightValue, '%');
        RowHtml += '</tr>';
        exit(RowHtml);
    end;

    //JMC - 2026-07-01
    local procedure BuildComponentsComparisonTables(ItemNo: Code[20]; PreviousVersion: Integer; CurrentVersion: Integer; IncludeCosts: Boolean): Text
    var
        PreviousLines: Record 50025;
        CurrentLines: Record 50025;
        PreviousHeader: Record 50024;
        CurrentHeader: Record 50024;
        TempUnmatchedPrevious: Record 50025 temporary;
        TempChangedLinesPrev: Record 50025 temporary;
        TempChangedLinesCurr: Record 50025 temporary;
        MatchedCurrentLineNos: List of [Integer];
        TableHtml: Text;
        PreviousTableHtml: Text;
        CurrentTableHtml: Text;
        FoundPrevious: Boolean;
        PrevQuantityPerLot: Decimal;
        CurrQuantityPerLot: Decimal;
        PrevTotalCost: Decimal;
        CurrTotalCost: Decimal;
    begin
        // Obtener headers
        PreviousHeader.Reset();
        PreviousHeader.SetRange("Item No.", ItemNo);
        PreviousHeader.SetRange("BOM Version", PreviousVersion);
        if not PreviousHeader.FindFirst() then
            exit('');

        CurrentHeader.Reset();
        CurrentHeader.SetRange("Item No.", ItemNo);
        CurrentHeader.SetRange("BOM Version", CurrentVersion);
        if not CurrentHeader.FindFirst() then
            exit('');

        PreviousLines.SetRange("Parent Item No.", ItemNo);
        PreviousLines.SetRange("BOM Version", PreviousVersion);
        PreviousLines.SetRange(Type, PreviousLines.Type::Item);
        PreviousLines.SetRange(Maquila, false);
        if PreviousLines.FindSet() then
            repeat
                TempUnmatchedPrevious := PreviousLines;
                TempUnmatchedPrevious.Insert();
            until PreviousLines.Next() = 0;

        CurrentLines.Reset();
        CurrentLines.SetRange("Parent Item No.", ItemNo);
        CurrentLines.SetRange("BOM Version", CurrentVersion);
        CurrentLines.SetRange(Type, CurrentLines.Type::Item);
        CurrentLines.SetRange(Maquila, false);

        // Match unchanged duplicates first, regardless of their line numbers.
        if CurrentLines.FindSet() then
            repeat
                TempUnmatchedPrevious.Reset();
                TempUnmatchedPrevious.SetRange("No.", CurrentLines."No.");
                if IncludeCosts then
                    TempUnmatchedPrevious.SetRange("Quantity per", CurrentLines."Quantity per");
                TempUnmatchedPrevious.SetRange("Variant Code", CurrentLines."Variant Code");
                TempUnmatchedPrevious.SetRange("Proveedor por Defecto", CurrentLines."Proveedor por Defecto");
                if TempUnmatchedPrevious.FindFirst() then begin
                    MatchedCurrentLineNos.Add(CurrentLines."Line No.");
                    TempUnmatchedPrevious.Delete();
                end;
            until CurrentLines.Next() = 0;

        if CurrentLines.FindSet() then
            repeat
                if not MatchedCurrentLineNos.Contains(CurrentLines."Line No.") then begin
                    TempUnmatchedPrevious.Reset();
                    TempUnmatchedPrevious.SetRange("No.", CurrentLines."No.");
                    TempUnmatchedPrevious.SetRange("Line No.", CurrentLines."Line No.");
                    FoundPrevious := TempUnmatchedPrevious.FindFirst();
                    if not FoundPrevious then begin
                        TempUnmatchedPrevious.SetRange("Line No.");
                        FoundPrevious := TempUnmatchedPrevious.FindFirst();
                    end;

                    if FoundPrevious then begin
                        if IncludeCosts or
                           (TempUnmatchedPrevious."Proveedor por Defecto" <> CurrentLines."Proveedor por Defecto") or
                           (TempUnmatchedPrevious."Variant Code" <> CurrentLines."Variant Code") then
                            if IsUnblockedEmailComponent(TempUnmatchedPrevious."No.") then begin
                                TempChangedLinesPrev := TempUnmatchedPrevious;
                                TempChangedLinesPrev.Insert();
                            end;
                        if IncludeCosts or
                           (TempUnmatchedPrevious."Proveedor por Defecto" <> CurrentLines."Proveedor por Defecto") or
                           (TempUnmatchedPrevious."Variant Code" <> CurrentLines."Variant Code") then
                            if IsUnblockedEmailComponent(CurrentLines."No.") then begin
                                TempChangedLinesCurr := CurrentLines;
                                TempChangedLinesCurr.Insert();
                            end;
                        TempUnmatchedPrevious.Delete();
                    end else
                        if IncludeCosts or (CurrentLines."Proveedor por Defecto" <> '') or (CurrentLines."Variant Code" <> '') then
                            if IsUnblockedEmailComponent(CurrentLines."No.") then begin
                                TempChangedLinesCurr := CurrentLines;
                                TempChangedLinesCurr.Insert();
                            end;
                end;
            until CurrentLines.Next() = 0;

        TempUnmatchedPrevious.Reset();
        if TempUnmatchedPrevious.FindSet() then
            repeat
                if IncludeCosts or (TempUnmatchedPrevious."Proveedor por Defecto" <> '') or (TempUnmatchedPrevious."Variant Code" <> '') then
                    if IsUnblockedEmailComponent(TempUnmatchedPrevious."No.") then begin
                        TempChangedLinesPrev := TempUnmatchedPrevious;
                        TempChangedLinesPrev.Insert();
                    end;
            until TempUnmatchedPrevious.Next() = 0;

        // Si no hay cambios, devolver cadena vacía
        if TempChangedLinesPrev.IsEmpty() and TempChangedLinesCurr.IsEmpty() then
            exit('');

        // Construir tabla de VERSIÓN ANTERIOR
        PreviousTableHtml := '<table border="1" cellpadding="6" cellspacing="0" style="border-collapse:collapse; width:100%;">';
        PreviousTableHtml += '<tr style="background-color:#666;color:#fff;">';
        PreviousTableHtml += '<th>Nº</th><th>Descripción</th><th>Proveedor</th><th>Marca</th><th>Cantidad por Lote</th><th>Cód. unidad medida</th>';
        if IncludeCosts then
            PreviousTableHtml += '<th>Coste Estándar Marcado</th><th>Coste Total</th>';
        PreviousTableHtml += '</tr>';

        if TempChangedLinesPrev.FindSet() then
            repeat
                PrevQuantityPerLot := TempChangedLinesPrev."Quantity per" * PreviousHeader."Lote Receta";
                PrevTotalCost := PrevQuantityPerLot * TempChangedLinesPrev.CosteUnitario;

                PreviousTableHtml += '<tr>';
                PreviousTableHtml += '<td style="padding:4px;">' + TempChangedLinesPrev."No." + '</td>';
                PreviousTableHtml += '<td style="padding:4px;">' + TempChangedLinesPrev.Description + '</td>';
                PreviousTableHtml += '<td style="padding:4px;">' + EncodeHtml(GetVendorName(TempChangedLinesPrev."Proveedor por Defecto")) + '</td>';
                PreviousTableHtml += '<td style="padding:4px;">' + TempChangedLinesPrev."Variant Code" + '</td>';
                PreviousTableHtml += '<td style="padding:4px; text-align:right;">' + Format(PrevQuantityPerLot, 0, '<Precision,2:2><Standard Format,0>') + '</td>';
                PreviousTableHtml += '<td style="padding:4px;">' + TempChangedLinesPrev."Unit of Measure Code" + '</td>';
                if IncludeCosts then begin
                    PreviousTableHtml += '<td style="padding:4px; text-align:right;">' + Format(TempChangedLinesPrev.CosteUnitario, 0, '<Precision,4:4><Standard Format,0>') + ' €</td>';
                    PreviousTableHtml += '<td style="padding:4px; text-align:right;">' + Format(PrevTotalCost, 0, '<Precision,2:2><Standard Format,0>') + ' €</td>';
                end;
                PreviousTableHtml += '</tr>';
            until TempChangedLinesPrev.Next() = 0
        else begin
            if IncludeCosts then
                PreviousTableHtml += '<tr><td colspan="8" style="padding:8px; text-align:center; font-style:italic;">Sin componentes previos disponibles para mostrar</td></tr>'
            else
                PreviousTableHtml += '<tr><td colspan="6" style="padding:8px; text-align:center; font-style:italic;">Sin componentes previos disponibles para mostrar</td></tr>';
        end;

        PreviousTableHtml += '</table>';

        // Construir tabla de VERSIÓN ACTUAL
        CurrentTableHtml := '<table border="1" cellpadding="6" cellspacing="0" style="border-collapse:collapse; width:100%;">';
        CurrentTableHtml += '<tr style="background-color:#666;color:#fff;">';
        CurrentTableHtml += '<th>Nº</th><th>Descripción</th><th>Proveedor</th><th>Marca</th><th>Cantidad por Lote</th><th>Cód. unidad medida</th>';
        if IncludeCosts then
            CurrentTableHtml += '<th>Coste Estándar Marcado</th><th>Coste Total</th>';
        CurrentTableHtml += '</tr>';

        if TempChangedLinesCurr.FindSet() then
            repeat
                CurrQuantityPerLot := TempChangedLinesCurr."Quantity per" * CurrentHeader."Lote Receta";
                CurrTotalCost := CurrQuantityPerLot * TempChangedLinesCurr.CosteUnitario;

                CurrentTableHtml += '<tr>';
                CurrentTableHtml += '<td style="padding:4px;">' + TempChangedLinesCurr."No." + '</td>';
                CurrentTableHtml += '<td style="padding:4px;">' + TempChangedLinesCurr.Description + '</td>';
                CurrentTableHtml += '<td style="padding:4px;">' + EncodeHtml(GetVendorName(TempChangedLinesCurr."Proveedor por Defecto")) + '</td>';
                CurrentTableHtml += '<td style="padding:4px;">' + TempChangedLinesCurr."Variant Code" + '</td>';
                CurrentTableHtml += '<td style="padding:4px; text-align:right;">' + Format(CurrQuantityPerLot, 0, '<Precision,2:2><Standard Format,0>') + '</td>';
                CurrentTableHtml += '<td style="padding:4px;">' + TempChangedLinesCurr."Unit of Measure Code" + '</td>';
                if IncludeCosts then begin
                    CurrentTableHtml += '<td style="padding:4px; text-align:right;">' + Format(TempChangedLinesCurr.CosteUnitario, 0, '<Precision,4:4><Standard Format,0>') + ' €</td>';
                    CurrentTableHtml += '<td style="padding:4px; text-align:right;">' + Format(CurrTotalCost, 0, '<Precision,2:2><Standard Format,0>') + ' €</td>';
                end;
                CurrentTableHtml += '</tr>';
            until TempChangedLinesCurr.Next() = 0
        else begin
            if IncludeCosts then
                CurrentTableHtml += '<tr><td colspan="8" style="padding:8px; text-align:center; font-style:italic;">Sin componentes actuales disponibles para mostrar</td></tr>'
            else
                CurrentTableHtml += '<tr><td colspan="6" style="padding:8px; text-align:center; font-style:italic;">Sin componentes actuales disponibles para mostrar</td></tr>';
        end;

        CurrentTableHtml += '</table>';

        // Construir layout con dos tablas: una encima de otra para mejor visualización
        TableHtml := '<table width="100%" cellpadding="0" cellspacing="0">';
        TableHtml += '<tr><td style="padding-bottom:20px;">';
        TableHtml += '<h4 style="background-color:#666;color:#ffffff;padding:8px;margin:0;">VERSIÓN ANTERIOR (v' + Format(PreviousVersion) + ')</h4>';
        TableHtml += PreviousTableHtml;
        TableHtml += '</td></tr>';
        TableHtml += '<tr><td>';
        TableHtml += '<h4 style="background-color:#666;color:#ffffff;padding:8px;margin:0;">VERSIÓN ACTUAL (v' + Format(CurrentVersion) + ')</h4>';
        TableHtml += CurrentTableHtml;
        TableHtml += '</td></tr>';
        TableHtml += '</table>';

        exit(TableHtml);
    end;

    //JMC - 2026-07-01
    local procedure BuildCurrentVersionComponentsTable(ItemNo: Code[20]; CurrentVersion: Integer; IncludeCosts: Boolean): Text
    var
        CurrentLines: Record 50025;
        CurrentHeader: Record 50024;
        TableHtml: Text;
        RowHtml: Text;
        QuantityPerLot: Decimal;
        TotalCost: Decimal;
    begin
        // Obtener header para calcular Cantidad por Lote
        CurrentHeader.Reset();
        CurrentHeader.SetRange("Item No.", ItemNo);
        CurrentHeader.SetRange("BOM Version", CurrentVersion);
        if not CurrentHeader.FindFirst() then
            exit('');

        // Obtener componentes de la versión actual
        CurrentLines.Reset();
        CurrentLines.SetRange("Parent Item No.", ItemNo);
        CurrentLines.SetRange("BOM Version", CurrentVersion);
        CurrentLines.SetRange(Type, CurrentLines.Type::Item);
        CurrentLines.SetRange(Maquila, false);

        if not CurrentLines.FindSet() then
            exit('');

        // Construir tabla HTML
        TableHtml := '<table border="1" cellpadding="6" cellspacing="0" style="border-collapse:collapse; width:100%;">';
        TableHtml += '<tr style="background-color:#333;color:#fff;">';
        TableHtml += '<th>Nº</th><th>Descripción</th><th>Proveedor</th><th>Marca</th><th>Cantidad por Lote</th><th>Cód. unidad medida</th>';
        if IncludeCosts then
            TableHtml += '<th>Coste Estándar Marcado</th><th>Coste Total</th>';
        TableHtml += '</tr>';

        repeat
            if IsUnblockedEmailComponent(CurrentLines."No.") then begin
                QuantityPerLot := CurrentLines."Quantity per" * CurrentHeader."Lote Receta";
                TotalCost := QuantityPerLot * CurrentLines.CosteUnitario;

                RowHtml += '<tr>';
                RowHtml += '<td style="padding:4px;">' + CurrentLines."No." + '</td>';
                RowHtml += '<td style="padding:4px;">' + CurrentLines.Description + '</td>';
                RowHtml += '<td style="padding:4px;">' + EncodeHtml(GetVendorName(CurrentLines."Proveedor por Defecto")) + '</td>';
                RowHtml += '<td style="padding:4px;">' + CurrentLines."Variant Code" + '</td>';
                RowHtml += '<td style="padding:4px; text-align:right;">' + Format(QuantityPerLot, 0, '<Precision,2:2><Standard Format,0>') + '</td>';
                RowHtml += '<td style="padding:4px;">' + CurrentLines."Unit of Measure Code" + '</td>';
                if IncludeCosts then begin
                    RowHtml += '<td style="padding:4px; text-align:right;">' + Format(CurrentLines.CosteUnitario, 0, '<Precision,4:4><Standard Format,0>') + ' €</td>';
                    RowHtml += '<td style="padding:4px; text-align:right;">' + Format(TotalCost, 0, '<Precision,2:2><Standard Format,0>') + ' €</td>';
                end;
                RowHtml += '</tr>';
            end;
        until CurrentLines.Next() = 0;

        if RowHtml = '' then
            exit('');
        TableHtml += RowHtml;
        TableHtml += '</table>';
        exit(TableHtml);
    end;

    local procedure IsUnblockedEmailComponent(ItemNo: Code[20]): Boolean
    var
        Item: Record Item;
    begin
        if not Item.Get(ItemNo) then begin
            Session.LogMessage('CP0003', 'Recipe email component excluded because the item no longer exists.', Verbosity::Warning, DataClassification::SystemMetadata, TelemetryScope::ExtensionPublisher, 'Category', 'Recipe email');
            exit(false);
        end;
        exit(not Item.Blocked);
    end;

    //JMC - 2026-06-22
    local procedure CheckBOMVersionChanges(ItemNo: Code[20]; PreviousVersion: Integer; CurrentVersion: Integer): Boolean
    var
        PreviousHeader: Record 50024;
        CurrentHeader: Record 50024;
        PreviousLines: Record 50025;
        CurrentLines: Record 50025;
        PreviousCount: Integer;
        CurrentCount: Integer;
    begin
        // Primero comparar los headers (costes, descripciones, etc.)
        PreviousHeader.Reset();
        PreviousHeader.SetRange("Item No.", ItemNo);
        PreviousHeader.SetRange("BOM Version", PreviousVersion);
        if not PreviousHeader.FindFirst() then
            exit(true); // No existe la versión anterior, hay cambio

        CurrentHeader.Reset();
        CurrentHeader.SetRange("Item No.", ItemNo);
        CurrentHeader.SetRange("BOM Version", CurrentVersion);
        if not CurrentHeader.FindFirst() then
            exit(true); // No existe la versión actual, hay cambio

        // Comparar campos clave del header
        if (PreviousHeader.StandarCost <> CurrentHeader.StandarCost) or
           (PreviousHeader.UnitCost <> CurrentHeader.UnitCost) or
           (PreviousHeader.CosteLMFijado <> CurrentHeader.CosteLMFijado) or
           (PreviousHeader.CostesGenerales <> CurrentHeader.CostesGenerales) or
           (PreviousHeader.ExWork <> CurrentHeader.ExWork) then
            exit(true); // Hay cambios en costes

        // Contar líneas en versión anterior
        PreviousLines.Reset();
        PreviousLines.SetRange("Parent Item No.", ItemNo);
        PreviousLines.SetRange("BOM Version", PreviousVersion);
        PreviousCount := PreviousLines.Count();

        // Contar líneas en versión actual
        CurrentLines.Reset();
        CurrentLines.SetRange("Parent Item No.", ItemNo);
        CurrentLines.SetRange("BOM Version", CurrentVersion);
        CurrentCount := CurrentLines.Count();

        // Si el número de líneas es diferente, hay cambios
        if PreviousCount <> CurrentCount then
            exit(true);

        // Comparar línea por línea
        if CurrentLines.FindSet() then
            repeat
                PreviousLines.Reset();
                PreviousLines.SetRange("Parent Item No.", ItemNo);
                PreviousLines.SetRange("BOM Version", PreviousVersion);
                PreviousLines.SetRange("Line No.", CurrentLines."Line No.");
                PreviousLines.SetRange(Type, CurrentLines.Type);
                PreviousLines.SetRange("No.", CurrentLines."No.");
                PreviousLines.SetRange("Quantity per", CurrentLines."Quantity per");
                if not PreviousLines.FindFirst() then
                    exit(true); // Hay diferencias
            until CurrentLines.Next() = 0;

        exit(false); // No hay cambios
    end;

    //JMC - 2026-06-22
    local procedure GetBOMVersionEmailRecipients(ItemLineCode: Code[20]; var CostRecipients: Text; var InfoRecipients: Text)
    var
        Recipient: Record "Fluctuation Recipient";
    begin
        case ItemLineCode of
            'ALIMENTACION':
                Recipient.SetRange("Recipient Type", "Fluctuation Recipient Type"::PT);
            'CATERING':
                Recipient.SetRange("Recipient Type", "Fluctuation Recipient Type"::CA);
            else begin
                Session.LogMessage('CP0001', 'Recipe version email not sent: unrecognized LINEA dimension.', Verbosity::Warning, DataClassification::SystemMetadata, TelemetryScope::ExtensionPublisher, 'Category', 'Recipe version email');
                exit;
            end;
        end;

        if Recipient.FindSet() then
            repeat
                if Recipient."Email Address" <> '' then begin
                    if Recipient."Include Costs" then begin
                        if CostRecipients <> '' then
                            CostRecipients += ';';
                        CostRecipients += Recipient."Email Address";
                    end else begin
                        if InfoRecipients <> '' then
                            InfoRecipients += ';';
                        InfoRecipients += Recipient."Email Address";
                    end;
                end;
            until Recipient.Next() = 0;
        if (CostRecipients = '') and (InfoRecipients = '') then
            Session.LogMessage('CP0002', 'Recipe version email not sent: no recipients configured for the recipient type.', Verbosity::Warning, DataClassification::SystemMetadata, TelemetryScope::ExtensionPublisher, 'Category', 'Recipe version email');
    end;

    //JMC - 2026-06-22
    [TryFunction]
    local procedure TrySendBOMVersionEmail(Recipients: Text; Subject: Text; Body: Text)
    var
        FluctuationSetup: Record "CP Recipe Fluctuation Setup";
        TempEmailAccount: Record "Email Account";
        EmailMessage: Codeunit "Email Message";
        Email: Codeunit Email;
        RecipientList: List of [Text];
    begin
        RecipientList := Recipients.Split(';');
        EmailMessage.Create(RecipientList, Subject, Body, true);
        if FluctuationSetup.GetEmailAccount(TempEmailAccount) then
            Email.Send(EmailMessage, TempEmailAccount)
        else
            Email.Send(EmailMessage);
    end;

    local procedure SendBOMVersionEmail(Recipients: Text; Subject: Text; Body: Text)
    begin
        if not TrySendBOMVersionEmail(Recipients, Subject, Body) then;
        // Silenciosamente ignorar errores de email
    end;

    //JMC - 2026-06-22
    local procedure BuildVersionTable(CurrentHeader: Record 50024; CompareHeader: Record 50024; IsPreviousVersion: Boolean): Text
    var
        TableHtml: Text;
        FieldRowLbl: Label '<tr%1><td style="font-weight:bold;padding:8px;background-color:#f0f0f0;">%2</td><td style="padding:8px;">%3</td></tr>', Comment = '%1=Style attribute, %2=Field name, %3=Field value';
        ElaborationText: Text;
    begin
        TableHtml := '<table border="1" cellpadding="0" cellspacing="0" style="border-collapse:collapse; width:100%;">';

        // BOM Version
        TableHtml += StrSubstNo(FieldRowLbl,
            GetFieldChangeStyle(CurrentHeader."BOM Version", CompareHeader."BOM Version"),
            'Versión LM',
            Format(CurrentHeader."BOM Version"));

        // Description
        TableHtml += StrSubstNo(FieldRowLbl,
            GetFieldChangeStyle(CurrentHeader.Description, CompareHeader.Description),
            'Descripción',
            CurrentHeader.Description);

        // Version Date
        TableHtml += StrSubstNo(FieldRowLbl,
            GetFieldChangeStyle(CurrentHeader."Version Date", CompareHeader."Version Date"),
            'Fecha Versión',
            Format(CurrentHeader."Version Date"));

        // Comment (assuming it exists)
        TableHtml += StrSubstNo(FieldRowLbl,
            '',
            'Comentario',
            '');

        // Elaboration
        ElaborationText := CurrentHeader.GetElaboration();
        if ElaborationText = '' then
            ElaborationText := '-';
        TableHtml += StrSubstNo(FieldRowLbl,
            GetFieldChangeStyle(ElaborationText, CompareHeader.GetElaboration()),
            'Elaboración',
            ElaborationText);

        // Standard Cost
        TableHtml += StrSubstNo(FieldRowLbl,
            GetFieldChangeStyle(CurrentHeader.StandarCost, CompareHeader.StandarCost),
            'Coste Estándar',
            Format(CurrentHeader.StandarCost, 0, '<Precision,2:2><Standard Format,0>') + ' €');

        // Unit Cost
        TableHtml += StrSubstNo(FieldRowLbl,
            GetFieldChangeStyle(CurrentHeader.UnitCost, CompareHeader.UnitCost),
            'Coste Unitario',
            Format(CurrentHeader.UnitCost, 0, '<Precision,2:2><Standard Format,0>') + ' €');

        // Coste LM Fijado
        TableHtml += StrSubstNo(FieldRowLbl,
            GetFieldChangeStyle(CurrentHeader.CosteLMFijado, CompareHeader.CosteLMFijado),
            'Coste LM Fijado',
            Format(CurrentHeader.CosteLMFijado, 0, '<Precision,2:2><Standard Format,0>') + ' €');

        // Costes Generales
        TableHtml += StrSubstNo(FieldRowLbl,
            GetFieldChangeStyle(CurrentHeader.CostesGenerales, CompareHeader.CostesGenerales),
            'Costes Generales',
            Format(CurrentHeader.CostesGenerales, 0, '<Precision,2:2><Standard Format,0>') + ' €');

        // ExWork
        TableHtml += StrSubstNo(FieldRowLbl,
            GetFieldChangeStyle(CurrentHeader.ExWork, CompareHeader.ExWork),
            'ExWork',
            Format(CurrentHeader.ExWork, 0, '<Precision,2:2><Standard Format,0>') + ' €');

        // Lote Receta
        TableHtml += StrSubstNo(FieldRowLbl,
            GetFieldChangeStyle(CurrentHeader."Lote Receta", CompareHeader."Lote Receta"),
            'Lote Receta',
            Format(CurrentHeader."Lote Receta"));

        // Base Unit of Measure
        TableHtml += StrSubstNo(FieldRowLbl,
            GetFieldChangeStyle(CurrentHeader."Base Unit of Measure", CompareHeader."Base Unit of Measure"),
            'Unidad Base',
            CurrentHeader."Base Unit of Measure");

        // Statistics Lot
        TableHtml += StrSubstNo(FieldRowLbl,
            GetFieldChangeStyle(CurrentHeader."Statistics Lot", CompareHeader."Statistics Lot"),
            'Lote Estadísticas',
            Format(CurrentHeader."Statistics Lot"));

        // Statistics Unit of Measurement
        TableHtml += StrSubstNo(FieldRowLbl,
            GetFieldChangeStyle(CurrentHeader."Statistics Unit of Measurement", CompareHeader."Statistics Unit of Measurement"),
            'Unidad Medida Estadísticas',
            CurrentHeader."Statistics Unit of Measurement");

        TableHtml += '</table>';
        exit(TableHtml);
    end;

    local procedure GetNumericChangeColor(CurrentValue: Decimal; CompareValue: Decimal; HasComparisonBaseline: Boolean): Text
    begin
        if not HasComparisonBaseline or (CurrentValue = CompareValue) then
            exit('');

        if CurrentValue > CompareValue then
            exit('background-color:#ffcccc;');
        exit('background-color:#ccffcc;');
    end;

    //JMC - 2026-06-22
    local procedure GetFieldChangeStyle(CurrentValue: Variant; CompareValue: Variant): Text
    var
        CurrentDec: Decimal;
        CompareDec: Decimal;
        CurrentText: Text;
        CompareText: Text;
        CurrentInt: Integer;
        CompareInt: Integer;
        CurrentDate: Date;
        CompareDate: Date;
    begin
        // Para valores decimales (costes)
        if CurrentValue.IsDecimal() then begin
            CurrentDec := CurrentValue;
            CompareDec := CompareValue;
            if CurrentDec = CompareDec then
                exit('');
            if CurrentDec > CompareDec then
                exit(' style="background-color:#ffcccc;"')  // Rojo claro para incremento
            else
                exit(' style="background-color:#ccffcc;"'); // Verde claro para reducción
        end;

        // Para valores de texto
        if CurrentValue.IsText() then begin
            CurrentText := CurrentValue;
            CompareText := CompareValue;
            if CurrentText = CompareText then
                exit('')
            else
                exit(' style="background-color:#fff3cd;"'); // Amarillo claro para cambio
        end;

        // Para valores enteros
        if CurrentValue.IsInteger() then begin
            CurrentInt := CurrentValue;
            CompareInt := CompareValue;
            if CurrentInt = CompareInt then
                exit('')
            else
                exit(' style="background-color:#fff3cd;"');
        end;

        // Para valores de fecha
        if CurrentValue.IsDate() then begin
            CurrentDate := CurrentValue;
            CompareDate := CompareValue;
            if CurrentDate = CompareDate then
                exit('')
            else
                exit(' style="background-color:#fff3cd;"');
        end;

        exit('');
    end;

    //JMC - 2026-06-25
    local procedure BuildComponentsComparisonTable(ItemNo: Code[20]; PreviousVersion: Integer; CurrentVersion: Integer): Text
    var
        PreviousLines: Record 50025;
        CurrentLines: Record 50025;
        TempChangedLines: Record 50025 temporary;
        ComponentItem: Record Item;
        Resource: Record Resource;
        PreviousHeader: Record 50024;
        CurrentHeader: Record 50024;
        TableHtml: Text;
        HasChanges: Boolean;
        TypeText: Text;
        ComponentDesc: Text;
        UnitCost: Decimal;
        TotalCost: Decimal;
        QuantityPerLot: Decimal;
    begin
        // Recopilar todos los componentes de la versión actual
        CurrentLines.Reset();
        CurrentLines.SetRange("Parent Item No.", ItemNo);
        CurrentLines.SetRange("BOM Version", CurrentVersion);
        if CurrentLines.FindSet() then
            repeat
                HasChanges := false;

                // Buscar el mismo componente en la versión anterior
                PreviousLines.Reset();
                PreviousLines.SetRange("Parent Item No.", ItemNo);
                PreviousLines.SetRange("BOM Version", PreviousVersion);
                PreviousLines.SetRange("Line No.", CurrentLines."Line No.");

                if PreviousLines.FindFirst() then begin
                    // Comparar si hay cambios
                    if (PreviousLines.Type <> CurrentLines.Type) or
                       (PreviousLines."No." <> CurrentLines."No.") or
                       (PreviousLines."Quantity per" <> CurrentLines."Quantity per") or
                       (PreviousLines."Unit of Measure Code" <> CurrentLines."Unit of Measure Code") then
                        HasChanges := true;
                end else
                    HasChanges := true; // Componente nuevo

                if HasChanges then begin
                    TempChangedLines.Init();
                    TempChangedLines.TransferFields(CurrentLines);
                    TempChangedLines.Insert();
                end;
            until CurrentLines.Next() = 0;

        // Buscar componentes eliminados (están en anterior pero no en actual)
        PreviousLines.Reset();
        PreviousLines.SetRange("Parent Item No.", ItemNo);
        PreviousLines.SetRange("BOM Version", PreviousVersion);
        if PreviousLines.FindSet() then
            repeat
                CurrentLines.Reset();
                CurrentLines.SetRange("Parent Item No.", ItemNo);
                CurrentLines.SetRange("BOM Version", CurrentVersion);
                CurrentLines.SetRange("Line No.", PreviousLines."Line No.");
                if not CurrentLines.FindFirst() then begin
                    TempChangedLines.Init();
                    TempChangedLines.TransferFields(PreviousLines);
                    TempChangedLines."BOM Version" := CurrentVersion; // Marcar para identificar
                    if TempChangedLines.Insert() then;
                end;
            until PreviousLines.Next() = 0;

        // Si no hay cambios, devolver cadena vacía
        if TempChangedLines.IsEmpty() then
            exit('');

        // Obtener headers para calcular Cantidad por Lote
        PreviousHeader.Reset();
        PreviousHeader.SetRange("Item No.", ItemNo);
        PreviousHeader.SetRange("BOM Version", PreviousVersion);
        if not PreviousHeader.FindFirst() then
            exit('');

        CurrentHeader.Reset();
        CurrentHeader.SetRange("Item No.", ItemNo);
        CurrentHeader.SetRange("BOM Version", CurrentVersion);
        if not CurrentHeader.FindFirst() then
            exit('');

        // Construir tabla HTML
        TableHtml := '<table width="100%" cellpadding="10"><tr>';
        TableHtml += '<td width="50%" valign="top">';
        TableHtml += '<table border="1" cellpadding="0" cellspacing="0" style="border-collapse:collapse; width:100%; font-size:11px;">';
        TableHtml += '<tr style="background-color:#333;color:#fff;"><th>Línea</th><th>Tipo</th><th>Producto</th><th>Descripción</th><th>Cantidad por Lote</th><th>UDM</th><th>Coste Unit.</th><th>Coste Total</th></tr>';

        // Columna ANTERIOR
        if TempChangedLines.FindSet() then
            repeat
                PreviousLines.Reset();
                PreviousLines.SetRange("Parent Item No.", ItemNo);
                PreviousLines.SetRange("BOM Version", PreviousVersion);
                PreviousLines.SetRange("Line No.", TempChangedLines."Line No.");

                if PreviousLines.FindFirst() then begin
                    case PreviousLines.Type of
                        PreviousLines.Type::Item:
                            TypeText := 'Producto';
                        PreviousLines.Type::Resource:
                            TypeText := 'Recurso';
                        else
                            TypeText := Format(PreviousLines.Type);
                    end;

                    ComponentDesc := '';
                    UnitCost := 0;
                    TotalCost := 0;

                    if PreviousLines.Type = PreviousLines.Type::Item then
                        if ComponentItem.Get(PreviousLines."No.") then begin
                            ComponentDesc := ComponentItem.Description;
                            UnitCost := ComponentItem."Standard Cost";
                        end;

                    if PreviousLines.Type = PreviousLines.Type::Resource then
                        if Resource.Get(PreviousLines."No.") then begin
                            ComponentDesc := Resource.Name;
                            UnitCost := Resource."Unit Cost";
                        end;

                    // Calcular Cantidad por Lote = Quantity per * Lote Receta
                    QuantityPerLot := PreviousLines."Quantity per" * PreviousHeader."Lote Receta";
                    // Coste Total = Cantidad por Lote * Coste Unitario
                    TotalCost := QuantityPerLot * UnitCost;

                    TableHtml += '<tr>';
                    TableHtml += '<td style="padding:4px;">' + Format(PreviousLines."Line No.") + '</td>';
                    TableHtml += '<td style="padding:4px;">' + TypeText + '</td>';
                    TableHtml += '<td style="padding:4px;">' + PreviousLines."No." + '</td>';
                    TableHtml += '<td style="padding:4px;">' + ComponentDesc + '</td>';
                    TableHtml += '<td style="padding:4px; text-align:right;">' + Format(QuantityPerLot, 0, '<Precision,2:2><Standard Format,0>') + '</td>';
                    TableHtml += '<td style="padding:4px;">' + PreviousLines."Unit of Measure Code" + '</td>';
                    TableHtml += '<td style="padding:4px; text-align:right;">' + Format(UnitCost, 0, '<Precision,2:2><Standard Format,0>') + ' €</td>';
                    TableHtml += '<td style="padding:4px; text-align:right;">' + Format(TotalCost, 0, '<Precision,2:2><Standard Format,0>') + ' €</td>';
                    TableHtml += '</tr>';
                end else begin
                    // Componente eliminado
                    TableHtml += '<tr style="background-color:#ffcccc;">';
                    TableHtml += '<td style="padding:4px;" colspan="8"><em>Componente eliminado</em></td>';
                    TableHtml += '</tr>';
                end;
            until TempChangedLines.Next() = 0;

        TableHtml += '</table></td>';

        // Columna ACTUAL
        TableHtml += '<td width="50%" valign="top">';
        TableHtml += '<table border="1" cellpadding="0" cellspacing="0" style="border-collapse:collapse; width:100%; font-size:11px;">';
        TableHtml += '<tr style="background-color:#333;color:#fff;"><th>Línea</th><th>Tipo</th><th>Producto</th><th>Descripción</th><th>Cantidad por Lote</th><th>UDM</th><th>Coste Unit.</th><th>Coste Total</th></tr>';

        if TempChangedLines.FindSet() then
            repeat
                CurrentLines.Reset();
                CurrentLines.SetRange("Parent Item No.", ItemNo);
                CurrentLines.SetRange("BOM Version", CurrentVersion);
                CurrentLines.SetRange("Line No.", TempChangedLines."Line No.");

                if CurrentLines.FindFirst() then begin
                    case CurrentLines.Type of
                        CurrentLines.Type::Item:
                            TypeText := 'Producto';
                        CurrentLines.Type::Resource:
                            TypeText := 'Recurso';
                        else
                            TypeText := Format(CurrentLines.Type);
                    end;

                    ComponentDesc := '';
                    UnitCost := 0;
                    TotalCost := 0;

                    if CurrentLines.Type = CurrentLines.Type::Item then
                        if ComponentItem.Get(CurrentLines."No.") then begin
                            ComponentDesc := ComponentItem.Description;
                            UnitCost := ComponentItem."Standard Cost";
                        end;

                    if CurrentLines.Type = CurrentLines.Type::Resource then
                        if Resource.Get(CurrentLines."No.") then begin
                            ComponentDesc := Resource.Name;
                            UnitCost := Resource."Unit Cost";
                        end;

                    // Calcular Cantidad por Lote = Quantity per * Lote Receta
                    QuantityPerLot := CurrentLines."Quantity per" * CurrentHeader."Lote Receta";
                    // Coste Total = Cantidad por Lote * Coste Unitario
                    TotalCost := QuantityPerLot * UnitCost;

                    // Determinar estilo según el cambio
                    PreviousLines.Reset();
                    PreviousLines.SetRange("Parent Item No.", ItemNo);
                    PreviousLines.SetRange("BOM Version", PreviousVersion);
                    PreviousLines.SetRange("Line No.", CurrentLines."Line No.");

                    if not PreviousLines.FindFirst() then
                        TableHtml += '<tr style="background-color:#ccffcc;">' // Verde para nuevo
                    else
                        TableHtml += '<tr style="background-color:#fff3cd;">'; // Amarillo para modificado

                    TableHtml += '<td style="padding:4px;">' + Format(CurrentLines."Line No.") + '</td>';
                    TableHtml += '<td style="padding:4px;">' + TypeText + '</td>';
                    TableHtml += '<td style="padding:4px;">' + CurrentLines."No." + '</td>';
                    TableHtml += '<td style="padding:4px;">' + ComponentDesc + '</td>';
                    TableHtml += '<td style="padding:4px; text-align:right;">' + Format(QuantityPerLot, 0, '<Precision,2:2><Standard Format,0>') + '</td>';
                    TableHtml += '<td style="padding:4px;">' + CurrentLines."Unit of Measure Code" + '</td>';
                    TableHtml += '<td style="padding:4px; text-align:right;">' + Format(UnitCost, 0, '<Precision,2:2><Standard Format,0>') + ' €</td>';
                    TableHtml += '<td style="padding:4px; text-align:right;">' + Format(TotalCost, 0, '<Precision,2:2><Standard Format,0>') + ' €</td>';
                    TableHtml += '</tr>';
                end else begin
                    // En columna actual pero eliminado (no debería ocurrir)
                    TableHtml += '<tr>';
                    TableHtml += '<td style="padding:4px;" colspan="8"><em>-</em></td>';
                    TableHtml += '</tr>';
                end;
            until TempChangedLines.Next() = 0;

        TableHtml += '</table></td>';
        TableHtml += '</tr></table>';

        exit(TableHtml);
    end;

    var
        TempEmailBuffer: Record "CP Recipe Price Fluctuation" temporary;
        ProcessedItemsInBatch: List of [Code[20]];
        PriceChangeInfoRecipes: List of [Code[20]];
        TriggerSourceDescription: Text;
        SuppressEvents: Boolean;
        SuppressMessages: Boolean;
        CurrentChangeSource: Option " ","AlxModCosteEstandar","Recipe Certification","Automatic Process","Manual";
        ConsolidatedEmailSubjectLbl: Label 'Fluctuación de coste detectada';
        PriceChangeEmailSubjectLbl: Label 'Cambio de precio de compra';
        ErrorEmailSubjectLbl: Label 'Recipe Cost Calculation Errors';
        ErrorEmailBodyLbl: Label '<h2>Recipe Cost Calculation Errors</h2><p>The following recipes had errors during cost recalculation:</p><p>%1</p>', Comment = '%1 = List of items with errors';
        NoEmailAccountConfiguredErr: Label 'No email account is configured in Recipe Fluctuation Setup. Please select an email account.';
        EmailSendFailedMsg: Label 'The email notification could not be sent. The process will continue.\Error: %1', Comment = '%1 = Error message';
        EmailOriginLbl: Label '<p><strong>Origen:</strong> %1</p>', Comment = '%1 = Trigger source description';
        EmailTdLbl: Label '<td>%1</td>', Comment = '%1 = Cell value';
        EmailTdFluctuationLbl: Label '<td>%1 (%2)</td>', Comment = '%1 = Fluctuation amount, %2 = Fluctuation percentage with symbol';
        TriggerItemCostChangedLbl: Label 'Cambio de coste estándar: %1 - %2', Comment = '%1 = Item No., %2 = Item Description';
        TriggerRawMaterialLbl: Label 'Materia prima: %1 - %2', Comment = '%1 = Item No., %2 = Item Description';
        TriggerRawMaterialNoDescLbl: Label 'Materia prima: %1', Comment = '%1 = Item No.';
        TriggerAllRecipesLbl: Label 'Proceso automático de todas las recetas';
        ProcessAllRecipesLocationLbl: Label 'Proceso de todas las recetas';
        ItemCostChangeLocationLbl: Label 'Cambio del coste estándar del producto (pantalla de origen no disponible)';
        UnknownLocationLbl: Label 'Origen no disponible';
        TriggerSubstitutionLbl: Label 'Sustitución de material en receta %5: %1 (%2) → %3 (%4)', Comment = '%1 = Old Item No., %2 = Old Description, %3 = New Item No., %4 = New Description, %5 = Parent Item No.';
        EmailTriggerCostLbl: Label '<p style="color:#c00000;"><strong>Coste estandar anterior: %1 €</strong> // <strong>Coste estandar actual: %2 €</strong></p>', Comment = '%1 = Previous cost, %2 = Current cost';
        EmailBufferEntryNo: Integer;
        TriggerItemPreviousCost: Decimal;
        TriggerItemCurrentCost: Decimal;
        HasTriggerCosts: Boolean;
        TriggerLocation: Text;
        TriggerCostDetailsHtml: Text;
        PriceStandardRows: Text;
        PricePreviousRows: Text;
        PriceNewRows: Text;
        PricePreviousInfoRows: Text;
        PriceNewInfoRows: Text;
}
