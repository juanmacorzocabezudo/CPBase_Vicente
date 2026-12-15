table 60010 "CP Previous Best Vendor"
{
    Caption = 'Previous Best Vendor Price';
    DataClassification = CustomerContent;

    fields
    {
        field(1; "Price List Code"; Code[20])
        {
            Caption = 'Price List Code';
            TableRelation = "Price List Header".Code;
        }
        field(2; "Item No."; Code[20])
        {
            Caption = 'Item No.';
            TableRelation = Item."No.";
        }
        field(3; "Previous Price"; Decimal)
        {
            Caption = 'Previous Price';
        }
        field(4; "Previous Vendor No."; Code[20])
        {
            Caption = 'Previous Vendor No.';
            TableRelation = Vendor."No.";
        }
        field(5; "Previous Variant Code"; Code[20])
        {
            Caption = 'Previous Variant Code';
        }
    }

    keys
    {
        key(PK; "Price List Code", "Item No.")
        {
            Clustered = true;
        }
    }
}
