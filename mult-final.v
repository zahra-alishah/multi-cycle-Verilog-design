`timescale 1ns/100ps

   `define ADD  4'b0000
   `define SUB  4'b0001
   `define SLT  4'b0010
   `define SLTU 4'b0011
   `define AND  4'b0100
   `define XOR  4'b0101
   `define OR   4'b0110
   `define NOR  4'b0111
   `define LUI  4'b1000
`default_nettype none

module multi_cycle_mips(

   input wire clk,
   input wire reset,

   // Memory Ports
   output wire  [31:0] mem_addr,             //PC
   input  wire  [31:0] mem_read_data,        //Instruction
   output wire  [31:0] mem_write_data,       //Data
   output wire         mem_read,             //IRwrite
   output wire         mem_write             
);

   // Data Path Registers
   reg MRE, MWE;
   reg [31:0] A, B, PC, IR, MDR, MAR;

   // Data Path Control Lines, don't forget, regs are not always register !!
   reg setMRE, clrMRE, setMWE, clrMWE;
   reg Awrt, Bwrt, RFwrt, PCwrt, IRwrt, MDRwrt, MARwrt;

   // Memory Ports Bindings
   assign mem_addr = MAR;
   assign mem_read = MRE;
   assign mem_write = MWE;
   assign mem_write_data = B;

   // Mux & ALU Control Line
   reg [3:0] aluOp;
   reg [1:0] aluSelB;
   reg SgnExt, aluSelA, IorD;
   reg [1:0] RegDst;
   reg [2:0]MemtoReg;
   // Wiring
   wire aluZero;
   reg [1:0]  PCSrc;

   wire [31:0] aluResult, RD1, RD2;

   wire [ 4:0] RR1 = IR[25:21];
   wire [ 4:0] RR2 = IR[20:16];
   wire [31:0] hi_multu,lo_multu;

   //***********************************************************************************************************************************************

   wire [31:0] WD = MemtoReg==3'b000 ? aluResult :
                    MemtoReg==3'b001 ? MDR       :
                    MemtoReg==3'b010 ? PC        :
                    MemtoReg==3'b011 ? hi_multu  : 
                    MemtoReg==3'b100 ? lo_multu  : 32'bx;

   wire [ 4:0] WR  = RegDst==2'b10 ? 5'b11111 :           //*************************************************************
                     RegDst==2'b01 ? IR[15:11] :
                     RegDst==2'b00 ? IR[20:16] : 5'b00000;             

   wire [31:0] ResultPCsrc = PCSrc==2'b10 ? aluResult : 
                             PCSrc==2'b01 ? { PC[31:28], IR[25:0], 2'b00} :
                             PCSrc==2'b00 ? A : 32'b0 ;
   // Clocked Registers
   always @( posedge clk ) begin
      if( reset )
         PC <= #0.1 32'h00000000;
      else if( PCwrt )
      begin
         PC <= #0.1 ResultPCsrc;
         
      end


      if( Awrt ) A <= #0.1 RD1;
      if( Bwrt ) B <= #0.1 RD2;

      if( MARwrt ) MAR <= #0.1 IorD ? aluResult : PC;

      if( IRwrt ) IR <= #0.1 mem_read_data;
      if( MDRwrt ) MDR <= #0.1 mem_read_data;

      if( reset | clrMRE ) MRE <= #0.1 1'b0;
          else if( setMRE) MRE <= #0.1 1'b1;

      if( reset | clrMWE ) MWE <= #0.1 1'b0;
          else if( setMWE) MWE <= #0.1 1'b1;
   end


   // Register File
   reg_file rf(
      .write( RFwrt ),
      .*
   );

   // Sign/Zero Extension
   wire [31:0] SZout = SgnExt ? {{16{IR[15]}}, IR[15:0]} : {16'h0000, IR[15:0]};       //signExt = 1 >> signextended & sgnExt = 0 >> zeroetended

   // ALU-A Mux
   wire [31:0] aluA = aluSelA ? A : PC;



   // ALU-B Mux
   reg [31:0] aluB;
   always @(*)
   case (aluSelB)
      2'b00: aluB = B;
      2'b01: aluB = 32'h4;
      2'b10: aluB = SZout;                   //Istr[15:0] which is extended to 32bit
      2'b11: aluB = SZout << 2;              //all explained + multiply by 4 because of wordaligned
      default : aluB = 32'hxxxxxxxx;         //tp prevent making a latch
   endcase

   my_alu alu(
      .A( aluA ),
      .B( aluB ),
      .Op( aluOp ),                          //ALU opcode to select what operation

      .X( aluResult ),                       //output of alu
      .Z( aluZero )                          //Zeroflag foe beq
   );

//************************************************************************************************************************************
reg start_multu;
wire ready_multu;
   my_multu multu(
      .clk( clk ),  
      .start( start_multu ),
      .A( A ), 
      .B( B ), 
      .hi( hi_multu),
      .lo( lo_multu ),
      .ready( ready_multu )
    );


   // Controller Starts Here

   // Controller State Registers
   reg [4:0] state, nxt_state;

   // State Names & Numbers
   localparam
      RESET = 0, FETCH1 = 1, FETCH2 = 2, FETCH3 = 3, DECODE = 4,
      EX_ALU_R = 7, EX_ALU_I = 8,
      EX_LW_1 = 11, EX_LW_2 = 12, EX_LW_3 = 13, EX_LW_4 = 14, EX_LW_5 = 15,
      EX_SW_1 = 21, EX_SW_2 = 22, EX_SW_3 = 23,
      EX_BRA_1 = 25, EX_BRA_2 = 26,
      EX_j = 27,
      EX_mult_1 = 29, EX_mult_2 = 30;

   // State Clocked Register 
   always @(posedge clk)
      if(reset)
         state <= #0.1 RESET;
      else
         state <= #0.1 nxt_state;

   task PrepareFetch;
      begin
         IorD = 0;
         setMRE = 1;
         MARwrt = 1;
         nxt_state = FETCH1;
      end
   endtask

   // State Machine Body Starts Here
   always @( * ) begin

      nxt_state = 'bx;

      SgnExt = 'bx; IorD = 'bx;
      MemtoReg = 'bx; RegDst = 'bx;
      aluSelA = 'bx; aluSelB = 'bx; aluOp = 'bx;

      PCwrt = 0;
      Awrt = 0; Bwrt = 0;
      RFwrt = 0; IRwrt = 0;
      MDRwrt = 0; MARwrt = 0;
      setMRE = 0; clrMRE = 0;
      setMWE = 0; clrMWE = 0;

      case(state)

         RESET:
            PrepareFetch;

         FETCH1:
            nxt_state = FETCH2;

         FETCH2:
            nxt_state = FETCH3;

         FETCH3: begin
            IRwrt = 1;
            PCwrt = 1;
            clrMRE = 1;
            aluSelA = 0;
            aluSelB = 2'b01;
            aluOp = `ADD;
            PCSrc = 2'b10;
            nxt_state = DECODE;
         end

         DECODE: begin
            Awrt = 1;
            Bwrt = 1;
            case( IR[31:26] )
               6'b000_000:             // R-format
                  case( IR[5:3] )
                     3'b000: ;
                     3'b001:  begin
                     case(IR[5:0])
                     6'b001000:
                     nxt_state=EX_j;   //jr
                     6'b001001:                  //jalr
                     begin
                              RegDst=2'b10;
                              MemtoReg=3'b010;
                              RFwrt=1;
                              nxt_state=EX_j;                
                     end
                     endcase
                     end

                     3'b010: begin
                       case(IR[2:0])
                       3'b000:                //mfhi
                              begin
                              RegDst=2'b01;
                              RFwrt=1;
                              MemtoReg=3'b011;
                              nxt_state=RESET;
                              end
                        3'b010:               //mflo
                              begin
                              RegDst=2'b01;
                              RFwrt=1;
                              MemtoReg=3'b100; 
                              nxt_state=RESET;
                              end     
                              endcase 
                     end

                     3'b011: 
                        begin
                           case(IR[2:0])
                           3'b001:
                           nxt_state = EX_mult_1;
                           endcase
                        end
                     3'b100: nxt_state = EX_ALU_R;
                     3'b101: nxt_state = EX_ALU_R;
                     3'b110: ;
                     3'b111: ;
                  endcase

               6'b001_000,             // addi
               6'b001_001,             // addiu
               6'b001_010,             // slti
               6'b001_011,             // sltiu
               6'b001_100,             // andi
               6'b001_101,             // ori
               6'b001_110,             // xori
               6'b001_111:             //lui
                  nxt_state = EX_ALU_I;

               6'b100_011:
                  nxt_state = EX_LW_1;

               6'b101_011:
                  nxt_state = EX_SW_1;

               6'b000_100,
               6'b000_101:
                  nxt_state = EX_BRA_1;

               6'b000_010: begin            //j
                  PCSrc = 2'b01;
                  PCwrt = 1;
                  nxt_state = RESET;               
                end

               6'b000_011: begin           //jal
                  PCSrc = 2'b01;
                  PCwrt = 1;
                  MemtoReg = 3'b010;
                  RegDst = 2'b10;
                  RFwrt = 1;
                  nxt_state = RESET;               
                end

               //**********************************************************************************************************
               // rest of instructiones should be decoded here

            endcase
         end

         EX_ALU_R: begin
            // Awrt = 1;
            // Bwrt = 1;
            aluSelA = 1;
            aluSelB = 2'b00;
            RegDst = 2'b01;
            MemtoReg = 3'b000;
            RFwrt = 1;

            case(IR[5:0])
               6'b100000 : aluOp = `ADD;
               6'b100001 : aluOp = `ADD;
               6'b100010 : aluOp = `SUB;
               6'b100011 : aluOp = `SUB;
               6'b100100 : aluOp = `AND;
               6'b100101 : aluOp = `OR;
               6'b100110 : aluOp = `XOR;
               6'b101010 : aluOp = `SLT;
               6'b101011 : aluOp = `SLTU;
        endcase
            nxt_state = RESET;
         end

         EX_ALU_I: begin
            // Awrt = 1;
            // Bwrt = 0;
            aluSelA = 1;
            aluSelB = 2'b10;
            RFwrt = 1;
            MemtoReg = 3'b000;
            RegDst = 2'b00;
            case(IR[31:26])
               6'b001_000 : begin
                  aluOp = `ADD;
                  SgnExt = 1;
               end             // addi
               6'b001_001 : begin
                  aluOp = `ADD;
                  SgnExt = 0;             // addiu
               end
               6'b001_010 : begin
                  aluOp = `SLT;
                  SgnExt = 1;             // slti
               end
               6'b001_011 : begin
                  aluOp = `SLTU;
                  SgnExt = 0;             // sltiu
               end  
               6'b001_100 : begin
                  aluOp = `AND;
                  SgnExt = 0;             // andi
               end
               6'b001_101 : begin
                  aluOp = `OR;
                  SgnExt = 0;             // ori
               end
               6'b001_110 : begin
                  aluOp = `XOR;
                  SgnExt = 0;             // xori
               end
               6'b001_111 : begin
                  aluOp = `LUI;
                  SgnExt = 0;             //lui
               end
            endcase

            nxt_state = RESET;

         end

         EX_LW_1: begin

            // Awrt = 1;
            // Bwrt = 0;
            SgnExt = 1;
            aluSelA = 1;
            aluSelB = 2'b10;
            aluOp = `ADD;
            IorD = 1;
            MARwrt = 1;
            setMRE = 1;
            nxt_state = EX_LW_2;

         end

         EX_LW_2: begin
            nxt_state = EX_LW_3;
         end

         EX_LW_3: begin
            nxt_state = EX_LW_4;
         end

         EX_LW_4: begin
            clrMRE = 1;
            // setMRE = 1;
            MDRwrt = 1;
            // IRwrt = 0;
            nxt_state = EX_LW_5;
         end

         EX_LW_5: begin
            MemtoReg = 3'b001;
            RegDst = 2'b00;
            // IRwrt = 1;
            RFwrt = 1;
            nxt_state = RESET;
         end

         EX_SW_1: begin
            // Awrt = 1;
            // Bwrt = 0;
            aluSelA = 1;
            aluSelB = 2'b10;
            SgnExt = 1;
            aluOp = `ADD;
            IorD = 1;
            MARwrt = 1;
            setMWE = 1;
            nxt_state = EX_SW_2;
         end

         EX_SW_2: begin
            clrMWE = 1;
            // setMRE = 0;
            nxt_state = EX_SW_3;
         end

         EX_SW_3: begin
            IorD = 0;
            MARwrt =1;
            setMRE = 1;
            nxt_state = FETCH1;
         end

         EX_BRA_1: begin
            // Awrt = 1;
            // Bwrt = 1;
            aluSelA = 1;
            aluSelB = 2'b00;
            aluOp = `SUB;
            case ( IR[31:26 ])
               6'b000100 : begin
                  if(aluZero)
                     nxt_state = EX_BRA_2;
                  else
                     nxt_state = RESET;
               end
               6'b000101 : begin
                  if(!aluZero)
                     nxt_state = EX_BRA_2;
                  else
                     nxt_state = RESET;
               end
      endcase     
         end

         EX_BRA_2: begin
            aluSelA = 0;
            aluSelB = 2'b11;
            aluOp = `ADD;
            // PCSrc = 10;
            PCwrt = 1;
            IorD = 1;
            MARwrt = 1;
            setMRE = 1;
            SgnExt = 1;
            PCSrc = 2'b10;
            nxt_state = FETCH1;            
         end

         EX_j: begin
            PCSrc = 2'b00;
            PCwrt = 1;
            nxt_state = RESET;        
        end

         EX_mult_1: begin
            start_multu = 1;
            nxt_state = EX_mult_2;
         end

         EX_mult_2: begin
            start_multu = 0;
            if( ready_multu== 0)
               nxt_state = EX_mult_2;
            else
               nxt_state = RESET;
         end
   
      endcase

   end

endmodule

//==============================================================================

module my_alu(
   input wire  [3:0] Op,
   input wire  [31:0] A,
   input wire  [31:0] B,
   output wire [31:0] X,
   output wire        Z
);

   wire sub = Op != `ADD;

   wire [31:0] bb = sub ? ~B : B;

   wire [32:0] sum = A + bb + sub;

   wire sltu = ! sum[32];

   wire v = sub ? 
        ( A[31] != B[31] && A[31] != sum[31] )
      : ( A[31] == B[31] && A[31] != sum[31] );

   wire slt = v ^ sum[31];

   reg [31:0] x;

   always @( * )
      case( Op )
         `ADD : x = sum;
         `SUB : x = sum;
         `SLT : x = slt;
         `SLTU: x = sltu;
         `AND : x =   A & B;
         `OR  : x =   A | B;
         `NOR : x = ~(A | B);
         `XOR : x =   A ^ B;
         `LUI : x = {B[15:0], 16'h0};
         default : x = 32'hxxxxxxxx;
      endcase

   assign #2 X = x;
   assign #2 Z = x == 32'h00000000;

endmodule


// module my_multu(
// //-----------------------Port directions and deceleration
//    input wire clk,  
//    input wire start,
//    input wire [31:0] A, 
//    input wire [31:0] B, 
//    output reg [31:0] hi,
//    output reg [31:0] lo,
//    output wire ready
//     );
// //------------------------------------------------------

// //----------------------------------- register deceleration
// reg [31:0]  Multiplicand;
// reg [31:0]  Multiplier;
// reg [6:0]  counter;
// reg [63:0] Product;
// integer b=0;
// //-------------------------------------------------------

// //------------------------------------- wire deceleration
// wire product_write_enable;
// wire [32:0] adder_output;
// wire [31:0] extended_product;
// //---------------------------------------------------------

// //-------------------------------------- combinational logic
// assign adder_output = Product[63:32] + (product_write_enable ? Multiplicand : 32'b0);
// assign product_write_enable = Multiplier[0];
// assign ready = counter[6];
// assign extended_product = ~Product[63:32];

// //---------------------------------------------------------

// //--------------------------------------- sequential Logic
// always @ (posedge clk)

//    if(start) begin
//       counter <= 7'h0 ;
//       Product <= 64'h0000;

//       // if( A[31] == 1 && B[31] == 0 )begin
//       //  Multiplicand <= ~A +1;
//       //  Multiplier <= B;
//       // end

//       // else if( A[31] == 0 && B[31] == 1 )begin
//       //  Multiplicand <= A;
//       //  Multiplier <= ~B +1;
//       // end

//       // else if( A[31] == 1 && B[31] == 1 )begin
//       //  Multiplicand <= ~A +1;
//       //  Multiplier <= ~B +1;
//       // end

//       // else if( A[31] == 0 && B[31] == 0 )begin
//        Multiplicand <= A;
//        Multiplier <= B;
//       // end

//    end
//    // else if(counter==6'b100000)begin
//    //          if( A[31] == 1 && B[31]== 0 )begin
//    //             Product <= ~Product +1;
//    //          end
//    //          if( B[31] == 1 && A[31]==0 )begin
//    //             Product <= ~Product +1;
//    //          end
//    //       end

//    else if(! ready) begin
//          counter <= counter + 1;
//          Multiplier <= Multiplier >> 1;
//          Product <= Product >> 1 ;  
//          b<=b+1;

//       if(product_write_enable)begin
//          Product[63:31] <= adder_output;
//       end

//       // if(counter==6'b011111)begin
//       //       if( A[31] == 1 && B[31]== 0 )begin
//       //          Product <= ~Product +1;
//       //       end
//       //       if( B[31] == 1 && A[31]==0 )begin
//       //          Product <= ~Product +1;
//       //       end
//       // end

//       hi <= Product[63:32];
//       lo <= Product[31:0];

//    end   

// endmodule


module my_multu(
//-----------------------Port directions and deceleration
   input wire clk,  
   input wire start,
   input wire [31:0] A, 
   input wire [31:0] B, 
   output reg [31:0] hi,
   output reg [31:0] lo,
   output wire ready
    );



//------------------------------------------------------

//----------------------------------- register deceleration
reg [63:0]  Multiplicand ;
reg [31:0]  Multiplier;
reg [5:0]   counter;
reg [63:0]  Product;
//-------------------------------------------------------

//------------------------------------- wire deceleration
wire product_write_enable;
wire [63:0] adder_output;
//---------------------------------------------------------

//-------------------------------------- combinational logic
assign adder_output = Multiplicand + Product;
assign product_write_enable = Multiplier[0];
assign ready = counter[5];
//---------------------------------------------------------

//--------------------------------------- sequential Logic
always @ (posedge clk)
   begin
   if(start) begin
      counter <= 6'h0 ;
      Multiplier <= B;
      Product <= 64'h0;
      Multiplicand <= {32'h0, A} ;
   end

   else if(! ready) begin
         counter <= counter + 1;
         Multiplier <= Multiplier >> 1;
         Multiplicand <= Multiplicand << 1;

      if(product_write_enable)
         Product <= adder_output;
   end

   hi <= Product[63:32];
   lo <= Product[31:0];
   end   

endmodule




//==============================================================================

module reg_file(
   input  wire clk,
   input  wire write,
   input  wire [4:0] WR,
   input  wire [31:0] WD,
   input  wire [4:0] RR1,
   input  wire [4:0] RR2,
   output wire [31:0] RD1,
   output wire [31:0] RD2
);

   reg [31:0] rf_data [0:31];

   assign #2 RD1 = rf_data[ RR1 ];
   assign #2 RD2 = rf_data[ RR2 ];   

   always @( posedge clk ) begin
      if ( write )
         rf_data[ WR ] <= WD;

      rf_data[0] <= 32'h00000000;
   end

endmodule

//==============================================================================